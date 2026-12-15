package live

import (
	"encoding/json"
	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/jackc/pgx/v5/pgxpool"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const version = `{"version":1}`

type operation struct {
	ID      string `json:"effect_id"`
	State   string `json:"effect_state"`
	URL     string `json:"status_url"`
	Stopped bool   `json:"stop_requested"`
}

func (c client) rename(t *testing.T, id, key, body string, status int) botResult {
	t.Helper()
	req, e := http.NewRequest("PATCH", c.url+bots+"/"+id, strings.NewReader(body))
	check(t, e)
	req.Header.Set("Origin", c.url)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Idempotency-Key", key)
	r, e := c.Do(req)
	check(t, e)
	defer r.Body.Close()
	if r.StatusCode != status {
		t.Fatalf("rename %d want %d", r.StatusCode, status)
	}
	var b botResult
	check(t, json.NewDecoder(r.Body).Decode(&b))
	return b
}
func (c client) probe(t *testing.T, id, key string) operation {
	t.Helper()
	var op operation
	read(t, c.call(t, bots+"/"+id+"/probe", key, `{"version":1,"expected_revision":2}`, 202), &op)
	if len(op.ID) != 36 || op.URL != "/api/operations/"+op.ID || op.State != "prepared" {
		t.Fatal("receipt")
	}
	return op
}
func (c client) wait(t *testing.T, op operation, want string) {
	t.Helper()
	until := time.Now().Add(8 * time.Second)
	for {
		var cur operation
		read(t, c.call(t, op.URL, "", "", 200), &cur)
		if cur.ID == op.ID && cur.State == want {
			return
		}
		if time.Now().After(until) {
			t.Fatalf("%s want %s got %s", op.ID, want, cur.State)
		}
		time.Sleep(50 * time.Millisecond)
	}
}

const saturate = `insert into run.events(tenant_id,bot_tenant_id,bot_id,consumer,kind,source,dedupe_key,payload,payload_hash,state,claim_owner,claim_generation,claim_until)
 select b.tenant_id,b.tenant_id,b.id,'runtime','input','capacity-test',n::text,j,encode(sha256(convert_to(j::text,'UTF8')),'hex'),
 'claimed',uuidv7(),1,clock_timestamp()+interval '20 seconds'
 from app.bots b join app.tenants t on t.id=b.tenant_id cross join generate_series(1,5)n
 cross join (select '{"schema_version":1}'::jsonb j) v where t.settings @> '{"development":true}';`
const freeSlots = `update run.events set state='dead',claim_owner=null,claim_until=null where source='capacity-test'`

func TestT0805(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	dir := t.TempDir()
	start := func() (client, func()) {
		c, stop := launch(t, t.TempDir(), "", "HISUDA_API_PASSWORD="+os.Getenv("HISUDA_API_PASSWORD"), "HISUDA_PROBE_DIR="+dir)
		return separate(t, c), stop
	}
	c, stop := start()
	c.register(t, random()[:18]+"@example.invalid", random())
	bot := c.create(t, random()).Bot
	key := random()
	body := `{"version":1,"name":"East","expected_revision":1}`
	renamed := c.rename(t, bot.ID, key, body, 200)
	if renamed.Bot.Revision != 2 || renamed.Bot.Name != "East" || c.rename(t, bot.ID, key, body, 200) != renamed {
		t.Fatal("receipt lost")
	}
	c.rename(t, bot.ID, key, strings.Replace(body, "East", "West", 1), 409)
	c.rename(t, bot.ID, random(), body, 409)
	if fixture(t, "select (select count(*) from run.runs)+(select count(*) from run.effects)+(select count(*) from run.events)") != "0" {
		t.Fatal("rename scheduled work")
	}
	path := bots + "/" + bot.ID + "/probe"
	probeBody := `{"version":1,"expected_revision":2}`
	c.expect(t, path, random(), probeBody, 403)
	fixture(t, `update app.grants set actions=array_append(actions,'bot.probe'),revision=revision+1 where revoked_at is null;`+saturate)
	blocked := c.probe(t, bot.ID, random())
	time.Sleep(350 * time.Millisecond)
	c.wait(t, blocked, "prepared")
	startAt := time.Now()
	cancelKey := random()
	var result operation
	read(t, c.call(t, blocked.URL+"/cancel", cancelKey, version, 200), &result)
	if !result.Stopped || result.State != "cancelled" || time.Since(startAt) >= time.Second {
		t.Fatal("cancel blocked")
	}
	t.Log("direct control", time.Since(startAt))
	c.expect(t, blocked.URL+"/cancel", cancelKey, version, 200)
	if fixture(t, "select count(*) from run.events where consumer='runtime' and state='claimed' and claim_generation=1") != "5" {
		t.Fatal("consumed runtime event")
	}
	// A queued authorization cannot survive a grant revision change.
	stale := c.probe(t, bot.ID, random())
	fixture(t, "update app.grants set revision=revision+1;"+freeSlots)
	c.wait(t, stale, "cancelled")
	if _, e := os.Stat(filepath.Join(dir, stale.ID)); !os.IsNotExist(e) {
		t.Fatal("revoked operation ran")
	}
	goodKey := random()
	good := c.probe(t, bot.ID, goodKey)
	c.wait(t, good, "succeeded")
	if c.probe(t, bot.ID, goodKey) != good {
		t.Fatal("same key changed effect")
	}
	if fixture(t, "select count(*) from run.effects where executor='product' and state='succeeded' and dispatch_generation=1 and originating_run_id is null") != "1" {
		t.Fatal("wrong executor")
	}
	other := separate(t, c)
	other.register(t, random()[:18]+"@example.invalid", random())
	other.expect(t, good.URL, "", "", 404)
	// Reject the post-I/O commit. The next server has only the original file and dispatch evidence.
	fixture(t, `create function run.drop_confirmation() returns trigger language plpgsql as $$begin perform pg_advisory_xact_lock(85913); perform pg_sleep(1.2); raise check_violation;end$$;
 create trigger lose_receipt before update of state on run.effects for each row
 when (new.executor='product' and new.state='succeeded') execute function run.drop_confirmation();`)
	lost := c.probe(t, bot.ID, random())
	marker := filepath.Join(dir, lost.ID)
	deadline := time.Now().Add(3 * time.Second)
	var before os.FileInfo
	for {
		info, err := os.Stat(marker)
		if err == nil && info.Size() == 64 {
			before = info
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("file not created")
		}
		time.Sleep(20 * time.Millisecond)
	}
	for fixture(t, "select pg_try_advisory_xact_lock(85913)") != "f" {
		if time.Now().After(deadline) {
			t.Fatal("slow confirmation was not reached")
		}
		time.Sleep(10 * time.Millisecond)
	}
	readAt := time.Now()
	c.wait(t, lost, "dispatching")
	c.expect(t, bots, "", "", 200)
	other.expect(t, "/api/auth/logout", random(), version, 200)
	if time.Since(readAt) >= time.Second || fixture(t, "select pg_try_advisory_xact_lock(85913)") != "f" {
		t.Fatal("read or logout blocked on product confirmation")
	}
	t.Log("status, bots and logout during slow confirmation", time.Since(readAt))
	stop()
	if fixture(t, "select count(*) from run.effects where state='dispatching' and receipt is null") != "1" {
		t.Fatal("fault not injected")
	}
	// Exercise the original low-privilege principal, not the fixture owner, for a stale writer.
	cfg, err := runtime.ReadDevConfig("../../deploy/dev.toml")
	check(t, err)
	api, err := cfg.Database.Connection("hisuda_api")
	check(t, err)
	pool, err := pgxpool.NewWithConfig(t.Context(), api)
	check(t, err)
	defer pool.Close()
	if _, err = pool.Exec(t.Context(), "select run.pick(uuidv7(),uuidv7(),'{\"Capacity\":5}')"); err == nil {
		t.Fatal("api may claim a specific runtime event")
	}
	if _, err = pool.Exec(t.Context(), "update run.effects set state='succeeded'"); err == nil {
		t.Fatal("worker has direct writes")
	}
	owner := fixture(t, "select dispatch_owner from run.effects where state='dispatching'")
	proof, err := os.ReadFile(marker)
	check(t, err)
	fixture(t, `drop trigger lose_receipt on run.effects; drop function run.drop_confirmation();`)
	u, e := url.Parse(c.url)
	check(t, e)
	next, _ := start()
	next.Jar.SetCookies(u, c.Jar.Cookies(u))
	next.wait(t, lost, "succeeded")
	var late string
	check(t, pool.QueryRow(t.Context(), "select app.finish_product($1,$2,1,$3,true)", lost.ID, owner, string(proof)).Scan(&late))
	if late != "stale" {
		t.Fatal("expired writer")
	}
	next.wait(t, lost, "succeeded")
	after, err := os.Stat(marker)
	check(t, err)
	if !os.SameFile(before, after) || before.ModTime() != after.ModTime() {
		t.Fatal("operation repeated")
	}
	if fixture(t, `select count(*) from run.effects where executor='product' and state='succeeded' and dispatch_generation=2
 and dispatch_evidence->'events' @> '[{"phase":"query"}]'`) != "1" {
		t.Fatal("missing query")
	}
	if fixture(t, `select not exists(select from run.runs) and not exists(select from app.usage) and
 not exists(select from run.dispatch_scopes where consumer='product' and active_admissions<>0)`) != "t" {
		t.Fatal("slot leak")
	}
	files, e := os.ReadDir(dir)
	check(t, e)
	if len(files) != 2 {
		t.Fatal("unexpected effect")
	}
	t.Log("original", good.ID, "recovered", lost.ID)
	// Existing mismatched file is never overwritten or considered proof.
	fixture(t, strings.Replace(saturate, "capacity-test", "collision", 1))
	conflict := next.probe(t, bot.ID, random())
	file := filepath.Join(dir, conflict.ID)
	check(t, os.WriteFile(file, []byte("different"), 0600))
	fixture(t, strings.Replace(freeSlots, "capacity-test", "collision", 1))
	next.wait(t, conflict, "unknown")
	var stopped operation
	read(t, next.call(t, conflict.URL+"/cancel", random(), version, 200), &stopped)
	if !stopped.Stopped || stopped.State != "unknown" {
		t.Fatal("unknown taken for cancellation")
	}
	data, e := os.ReadFile(file)
	check(t, e)
	if string(data) != "different" {
		t.Fatal("reissued operation")
	}
	fixture(t, "update app.grants set revoked_at=clock_timestamp(),revision=revision+1")
	next.expect(t, good.URL, "", "", 403)
	next.rename(t, bot.ID, key, body, 403)
}
