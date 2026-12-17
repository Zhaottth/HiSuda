package live

import (
	"context"
	"crypto/tls"
	"fmt"
	"github.com/Zhaottth/HiSuda/internal/server"
	"github.com/jackc/pgx/v5/pgxpool"
	"io"
	"net/http"
	"os"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

func dmClient(t *testing.T, model runtime.ModelInterface, mode string, configure ...func(*runtime.Database)) client {
	t.Helper()
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	if model == nil {
		if os.Getenv(runtime.DevKey) == "" {
			t.Fatal("missing live account")
		}
		c, _ := launch(t, t.TempDir(), "", "HISUDA_API_PASSWORD="+os.Getenv("HISUDA_API_PASSWORD"), "HISUDA_RUNTIME_PASSWORD="+os.Getenv("HISUDA_RUNTIME_PASSWORD"),
			runtime.DevKey+"="+os.Getenv(runtime.DevKey), "HTTPS_PROXY="+os.Getenv("HTTPS_PROXY"), "HISUDA_DM_MODE="+mode)
		return separate(t, c)
	}
	ca, cert, key := testTLS(t, t.TempDir())
	t.Setenv("HISUDA_TLS_CERT", cert)
	t.Setenv("HISUDA_TLS_KEY", key)
	if os.Getenv("HISUDA_LIVE") != "T12.02" && os.Getenv("HISUDA_LIVE") != "T09.03" && os.Getenv("HISUDA_LIVE") != "T09.04" && os.Getenv("HISUDA_LIVE") != "T10.01" && os.Getenv("HISUDA_LIVE") != "T13.01" {
		t.Setenv(runtime.DevKey, random())
	}
	t.Setenv("HISUDA_DM_MODE", mode)
	cfg, err := runtime.ReadDevConfig("../../deploy/dev.toml")
	check(t, err)
	for _, f := range configure {
		f(cfg.Database)
	}
	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan error, 1)
	go func() { done <- server.Serve(ctx, cfg, model, io.Discard) }()
	c := separate(t, client{&http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: ca}}}, "https://localhost:8000", ""})
	t.Cleanup(func() { cancel(); c.CloseIdleConnections(); check(t, <-done) })
	for deadline := time.Now().Add(3 * time.Second); time.Now().Before(deadline); {
		if resp, err := c.Get(c.url + "/health"); err == nil {
			resp.Body.Close()
			return c
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatal("TLS listener unavailable")
	return c
}

// Copy only the synthetic price policy. No donor identity, account or funds
// are made accessible to the new test principal.
func grantDM(t *testing.T, bot string) {
	t.Helper()
	fixture(t, fmt.Sprintf(`DO $$
 DECLARE t uuid; u uuid; a uuid; c uuid; j uuid; en app.entitlements; ts timestamptz:=clock_timestamp();
 BEGIN
 SELECT tenant_id,owner_user_id INTO STRICT t,u FROM app.bots WHERE id='%s';
 SELECT * INTO STRICT en FROM app.entitlements WHERE grant_key='dev-model' AND source_kind='dev' LIMIT 1;
 INSERT INTO app.entitlements(tenant_id,beneficiary_kind,beneficiary_id,source_kind,grant_key,benefits_snapshot,
 policy_digest,effective_from,effective_until,state,granted_by)
 VALUES(t,'user',u,'dm_test','dev-model',en.benefits_snapshot,en.policy_digest,ts,ts+interval '7 days','active','test');
 INSERT INTO app.quota_periods(tenant_id,beneficiary_kind,beneficiary_id,quota_key,unit,period_start,period_end,effective_policy_digest,limit_units)
 VALUES(t,'user',u,'advanced.week','tokens',ts,ts+interval '7 days',en.policy_digest,(en.benefits_snapshot->>'weekly')::bigint);
 INSERT INTO app.ledger_accounts(tenant_id,owner_kind,owner_id,unit,kind,balance_micro)
 VALUES(t,'user',u,'development','payer',10000000) RETURNING id INTO a;
 INSERT INTO app.ledger_accounts(tenant_id,owner_kind,owner_id,unit,kind,balance_micro)
 VALUES(t,'tenant',t,'development','clearing',-10000000) RETURNING id INTO c;
 INSERT INTO app.ledger_transactions(tenant_id,business_key,kind) VALUES(t,'dev/'||t,'grant') RETURNING id INTO j;
 INSERT INTO app.ledger_entries VALUES(t,j,1,a,'development',10000000),(t,j,2,c,'development',-10000000);
 UPDATE app.grants SET actions=actions||ARRAY['message.send','dm.infer'],expires_at=ts+interval '10 minutes',
 constraints=constraints||'{"execution":true,"cost":100000,"bot":"%s","account":"%s"}',revision=revision+1
 WHERE tenant_id=t AND principal_id=u AND constraints->>'execution'='false';
 IF NOT FOUND THEN RAISE check_violation; END IF;
 END $$`, bot, bot, runtime.DevAccount(os.Getenv(runtime.DevKey))))
}

type accepted struct {
	ID  string `json:"message_id"`
	URL string `json:"status_url"`
	Seq int    `json:"room_seq"`
}

const question = `{"version":1,"body":"What is 17 plus 25? Call SendMessage with just the number as body."}`

func dmSetup(t *testing.T, c client) (string, string) {
	t.Helper()
	c.register(t, random()[:24]+"@example.invalid", random())
	b := c.create(t, random()).Bot
	path := "/api/rooms/" + b.DM + "/messages"
	c.expect(t, path, random(), question, 403)
	grantDM(t, b.ID)
	c.expect(t, path, random(), `{"version":1,"body":"a","source_refs":[]}`, 422)
	return path, b.ID
}
func accept(t *testing.T, c client, path string) accepted {
	t.Helper()
	var first, second accepted
	key := random()
	read(t, c.call(t, path, key, question, 202), &first)
	read(t, c.call(t, path, key, question, 202), &second)
	if first != second || first.URL != path+"/"+first.ID || first.Seq < 1 {
		t.Fatal("unstable receipt")
	}
	c.expect(t, path, key, strings.Replace(question, "17", "18", 1), 409)
	c.expect(t, first.URL, "", "", 200)
	return first
}

func waitDM(t *testing.T, count int) {
	t.Helper()
	for end := time.Now().Add(49 * time.Second); time.Now().Before(end); {
		if fixture(t, "select count(*) from run.runs where state<>'active'") == fmt.Sprint(count) {
			return
		}
		time.Sleep(100 * time.Millisecond)
	}
	t.Fatal("missing terminal run", fixture(t, `select state,last_error from run.events;select state,phase from run.runs;select state,kind from run.effects`))
}
func checkDM(t *testing.T, c client, path string, input accepted) {
	t.Helper()
	if fixture(t, `select count(*) from app.messages`) != "2" || fixture(t, `select count(*) from app.visible_events`) != "2" ||
		fixture(t, `select count(*) from run.events`) != "1" || fixture(t, `select count(*) from run.history_entries where entry_kind='tool_result'`) != "1" ||
		fixture(t, `select count(*) from app.publications p join run.effects f on p.effect_id=f.id join run.effects m on m.id=p.model_id
 where f.executor='product' and f.kind='tool' and f.state='succeeded' and f.call_id is not null and f.request_id=m.request_id
 and f.receipt=p.receipts and m.state='succeeded' and p.permit->>'release_manifest'=m.args_ref#>>'{spec,ReleaseManifestRef}'`) != "1" {
		t.Fatal("publication transaction", fixture(t, "select kind,state from run.effects; select state,phase from run.runs"))
	}
	id := fixture(t, `select id from app.messages where sender_kind='bot' and seq=2`)
	for i := 0; i < 2; i++ {
		var row map[string]any
		read(t, c.call(t, path+"/"+id, "", "", 200), &row)
		if len(row) != 10 || row["id"] != id || row["room_seq"] != float64(2) || row["message_revision"] != float64(1) || row["created_at"] == nil || row["sender_id"] == nil || row["room_id"] == nil || row["body"] != "42" || row["reply_to_id"] != input.ID || row["state"] != "published" || row["sender_kind"] != "bot" {
			t.Fatal("public view")
		}
	}
	if fixture(t, `set time zone 'UTC';select bool_and(payload=app.public_view(m)) from app.visible_events e join app.messages m on e.event_key=m.id`) != "t" {
		t.Fatal("log exposure")
	}
	other := separate(t, c)
	other.register(t, random()[:24]+"@example.invalid", random())
	other.expect(t, path+"/"+id, "", "", 404)
	other.expect(t, path, random(), question, 403)
}

func TestT0901(t *testing.T) {
	if os.Getenv("HISUDA_LIVE") != "T09.01" {
		t.Skip("requires explicit T09.01 live budget")
	}
	c := dmClient(t, nil, "publish_complete")
	path, _ := dmSetup(t, c)
	start := time.Now()
	input := accept(t, c, path)
	waitDM(t, 1)
	t.Log(time.Since(start), fixture(t, `select f.id,f.request_id,f.receipt->>'provider',h.state,h.consumed_amount,f.receipt#>>'{usage,Input}',f.receipt#>>'{usage,Output}' from run.effects f join app.reservations h on h.effect_id=f.id`))
	checkDM(t, c, path, input)
	if fixture(t, `select count(*) from app.reservations h join app.usage u on u.effect_id=h.effect_id
 where h.state='settled' and h.consumed_amount>0 and u.purpose='dm.reply'`) != "1" {
		t.Fatal("metering")
	}
}

type controlledDM struct {
	runtime.ModelInterface
	reply func(runtime.ModelSpec) runtime.ModelReply
}

func (m controlledDM) Complete(_ context.Context, r *runtime.ModelRequest) (runtime.ModelReply, error) {
	spec, err := r.Claim()
	if err != nil {
		return runtime.ModelReply{}, err
	}
	result := m.reply(spec)
	result.RequestID = spec.RequestID
	result.Usage = runtime.Usage{State: "confirmed", Input: 100, Output: 12}
	result.ProviderRequestID = "fixture-" + spec.RequestID
	return result, nil
}
func TestDM(t *testing.T) {
	in := make(chan runtime.ModelSpec, 1)
	out := make(chan runtime.ModelReply, 1)
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		in <- s
		select {
		case r := <-out:
			return r
		case <-t.Context().Done():
			return runtime.ModelReply{}
		}
	}}, "publish_complete")
	path, bot := dmSetup(t, c)
	call := runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "call_one", Name: "SendMessage", Arguments: `{"body":"42"}`, Continuation: "private-handle"}}
	var pending []string
	for i, scenario := range []string{"ok", "private", "source_refs", "revision", "membership"} {
		input := accept(t, c, path)
		var s runtime.ModelSpec
		select {
		case s = <-in:
		case <-time.After(4 * time.Second):
			t.Fatal("no request", fixture(t, "select state,last_error from run.events;select state from run.runs;select state from run.effects"))
		}
		// 未公开的模型文本不算已答。换授权代次不带入旧输入。
		if scenario == "private" || scenario == "membership" {
			pending = nil
		}
		pending = append(pending, input.ID)
		if len(s.Messages) != 1 || s.Messages[0].Role != "user" || s.Messages[0].Call.ID != "" || !slices.Equal(s.InputIDs, pending) || strings.Contains(s.Messages[0].Content, "internal") || s.OutputMode != "publish_complete" {
			t.Fatal("private history")
		}
		result := call
		switch scenario {
		case "private":
			result = runtime.ModelReply{FinishReason: "stop", Text: "internal"}
		case "source_refs":
			result.Call.Arguments = `{"body":"42","source_refs":["ok"]}`
		case "revision":
			fixture(t, "update app.grants set revision=revision+1 where constraints->>'bot'='"+bot+"'")
		case "membership":
			fixture(t, "delete from app.room_members where bot_id='"+bot+"'")
		}
		out <- result
		waitDM(t, i+1)
		if i == 0 {
			checkDM(t, c, path, input)
			verifyReceipt(t)
		}
		if fixture(t, "select count(*) from app.messages where sender_kind='bot'") != "1" || fixture(t, "select count(*) from app.visible_events") != fmt.Sprint(i+2) {
			t.Fatal("unsafe publish", scenario)
		}
	}
	c.expect(t, path, random(), question, 403)
	if fixture(t, "select count(*) from run.effects where executor='product' and state='failed'") != "3" || fixture(t, "select count(*) from run.history_entries where entry_kind='tool_result'") != "4" {
		t.Fatal("unpaired calls")
	}
}

func verifyReceipt(t *testing.T) {
	t.Helper()
	// Alter each actual persisted source independently, without changing history.
	fixture(t, `do $$ declare m run.effects; patch jsonb; begin
 select * into strict m from run.effects where kind='model';
 perform app.dm_manifest(m.root_id,m.session_id,m.args_ref->'spec');
 for patch in select value from jsonb_array_elements('[{"AudienceScopeRef":"other"},{"SourceSnapshotRef":"other"},{"Messages":[{"role":"user","content":"secret"}]},{"Messages":[{"role":"assistant","content":"private","call":{"Continuation":"private"}}]},{"ReleaseManifestRef":"other"},{"Account":"other"}]') loop
 begin
 perform app.dm_manifest(m.root_id,m.session_id,(m.args_ref->'spec')||patch);
 raise exception 'unsafe';
 exception when insufficient_privilege then null; end;
 end loop;end $$`)
	cfg, e := runtime.ReadDevConfig("../../deploy/dev.toml")
	check(t, e)
	cc, e := cfg.Database.Connection("hisuda_runtime")
	check(t, e)
	pool, e := pgxpool.NewWithConfig(t.Context(), cc)
	check(t, e)
	defer pool.Close()
	p := strings.Split(fixture(t, `select a.id,a.claim_owner,a.claim_generation,f.request_id,f.call_id,f.receipt->>'message_id' from run.runs a join run.effects f on a.id=f.originating_run_id where f.executor='product'`), "|")
	var id string
	args := []any{p[0], p[1], p[2], p[3], p[4]}
	const query = `select run.send_receipt($1,$2,$3::text::bigint,$4,$5)->>'message_id'`
	check(t, pool.QueryRow(t.Context(), query, args...).Scan(&id))
	if id != p[5] {
		t.Fatal("lost original receipt")
	}
	if _, e = pool.Exec(t.Context(), `select run.send_message($1,$2,$3::text::bigint,$4,$5,'42',1)`, args...); e == nil {
		t.Fatal("stale writer")
	}
	args[2] = "99"
	if _, e = pool.Exec(t.Context(), query, args...); e == nil {
		t.Fatal("wrong generation")
	}
}
