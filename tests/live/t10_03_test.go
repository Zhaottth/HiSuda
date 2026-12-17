package live

import (
	"crypto/sha256"
	"fmt"
	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/jackc/pgx/v5/pgxpool"
	"net/http"
	"net/url"
	"os"
	"strings"
	"testing"
)

func decision(t *testing.T, c client, path, key, body string) int {
	t.Helper()
	req, e := http.NewRequest("POST", c.url+path, strings.NewReader(body))
	if e != nil {
		return 0
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Origin", c.url)
	req.Header.Set("Idempotency-Key", key)
	resp, e := c.Do(req)
	if e != nil {
		return 0
	}
	resp.Body.Close()
	return resp.StatusCode
}

func TestT1003(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	t.Run("consume_after_restart", consumeAfterRestart)
	const yes = `{"version":1,"expected_revision":1,"decision":"approve"}`
	const no = `{"version":1,"expected_revision":1,"decision":"deny"}`
	for _, mode := range []string{"race", "deny", "expire", "revoke", "changed", "restart"} {
		t.Run(mode, func(t *testing.T) {
			p := &computation{}
			c, path, bot := setupWork(t, p, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
				r := workReply(s)
				if s.Messages[0].Content == "change" {
					r.Call.Arguments = `{"amend":true,"body":"ok"}`
				}
				return r
			}})
			fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['task.approve','task.review'],constraints=constraints||'{"approval_seconds":60}',revision=revision+1 where constraints->>'bot'='%s'`, bot))
			postText(t, c, path, workQuestion)
			id := "owner_bot_id='" + bot + "'"
			waitValue(t, "select wait_spec->>'reason' from run.tasks where "+id, "approval")
			if p.starts.Load() != 0 || fixture(t, "select count(*) from run.occupancy where bot_id='"+bot+"'") != "0" {
				t.Fatal("approval holds resources")
			}
			aid := fixture(t, "select wait_spec->>'approval' from run.tasks where "+id)
			route := "/api/approvals/" + aid
			var view struct {
				State, Tool string
				Arguments   struct{ A, B int }
			}
			read(t, c.call(t, route, "", "", 200), &view)
			if view.State != "pending" || view.Tool != "multiply_integers" || view.Arguments.A != 17 || view.Arguments.B != 25 {
				t.Fatal("unsafe review")
			}
			other := separate(t, c)
			other.register(t, random()[:24]+"@example.invalid", random())
			other.expect(t, route+"/decision", random(), yes, 403)
			route += "/decision"
			switch mode {
			case "revoke":
				fixture(t, "update app.grants set revoked_at=clock_timestamp() where constraints->>'bot'='"+bot+"'")
				c.expect(t, route, random(), yes, 403)
				if p.starts.Load() != 0 {
					t.Fatal("revoked dispatch")
				}
				return
			case "changed":
				postText(t, c, path, "change")
				waitValue(t, "select checkpoint->>'constraint_revision' from run.tasks where "+id, "2")
				c.expect(t, route, random(), yes, 409)
				return
			case "deny":
				key := random()
				c.expect(t, route, key, no, 200)
				c.expect(t, route, key, no, 200)
				waitValue(t, "select state from run.tasks where "+id, "cancelled")
				if p.starts.Load() != 0 || fixture(t, "select count(*) from app.approvals where requested_by='"+bot+"' and consumed_at is null and state='denied'") != "1" {
					t.Fatal("denial repeated")
				}
				return
			case "expire":
				fixture(t, "update app.approvals set expires_at=clock_timestamp() where id='"+aid+"'")
				c.expect(t, route, random(), yes, 409)
				var renewed struct {
					ID string `json:"renewed_id"`
				}
				read(t, c.call(t, route, random(), `{"version":1,"expected_revision":1,"decision":"renew"}`, 200), &renewed)
				if renewed.ID == "" || renewed.ID == aid {
					t.Fatal("not renewed")
				}
				c.expect(t, route, random(), yes, 409)
				route = "/api/approvals/" + renewed.ID + "/decision"
				c.expect(t, route, random(), yes, 200)
			case "race":
				results := make(chan int, 2)
				for range 2 {
					go func() { results <- decision(t, c, route, random(), yes) }()
				}
				r1, r2 := <-results, <-results
				if !((r1 == 200 && r2 == 409) || (r1 == 409 && r2 == 200)) {
					t.Fatal("decision race", r1, r2)
				}
			case "restart":
				// The original run and its writer are gone. Only persisted state can bind the next worker.
				c.expect(t, route, random(), strings.Replace(yes, "revision\":1", "revision\":2", 1), 409)
				key := random()
				c.expect(t, route, key, yes, 200)
				c.expect(t, route, key, yes, 200)
				c.expect(t, route, key, no, 409)
			}
			waitValue(t, "select state from run.tasks where "+id, "succeeded")
			if p.starts.Load() != 1 || fixture(t, `select count(*) from app.approvals p join run.effects f on f.id=p.effect_id where requested_by='`+bot+`' and consumed_effect_id=f.id and consumed_at is not null and f.current_approval_id=p.id and f.permit_ref->>'hash'=f.intent_hash and f.state='succeeded' and f.dispatch_generation=1`) != "1" {
				t.Fatal("approval consumption")
			}
			if fixture(t, "select count(*) from run.events where bot_id='"+bot+"' and kind='review'") != "1" {
				t.Fatal("review")
			}
		})
	}
}

func consumeAfterRestart(t *testing.T) {
	var aid, account, bot string
	var hash [32]byte
	if !t.Run("stop_service", func(t *testing.T) {
		c, path, b := setupWork(t, &computation{}, controlledDM{reply: workReply})
		bot = b
		fixture(t, "update app.grants set actions=actions||array['task.approve'],constraints=constraints||'{\"approval_seconds\":60}',revision=revision+1 where constraints->>'bot'='"+bot+"'")
		postText(t, c, path, workQuestion)
		waitValue(t, "select wait_spec->>'reason' from run.tasks where owner_bot_id='"+bot+"'", "approval")
		aid = fixture(t, "select id from app.approvals where requested_by='"+bot+"'")
		u, e := url.Parse(c.url)
		check(t, e)
		hash = sha256.Sum256([]byte(c.Jar.Cookies(u)[0].Value))
		account = runtime.DevAccount(os.Getenv(runtime.DevKey))
	}) {
		return
	}
	// Both original service pools have been closed. Reopen real low-privilege logins.
	cfg, e := runtime.ReadDevConfig("../../deploy/dev.toml")
	check(t, e)
	cc, e := cfg.Database.Connection("hisuda_api")
	check(t, e)
	ctx := t.Context()
	api, e := pgxpool.NewWithConfig(ctx, cc)
	check(t, e)
	defer api.Close()
	_, e = api.Exec(ctx, "select app.decide_approval($1,$2,$3,1,'approve')", hash[:], aid, random())
	check(t, e)
	r := runtimePool(t)
	worker := random()[:32]
	var event, rid string
	var gen, epoch int64
	// 旧程序不能带走待恢复任务。
	if _, err := r.Exec(ctx, `select * from run.pick(null,$1,$2::jsonb||'{"DM":true}')`, worker, cfg.Dispatch); err == nil || !strings.Contains(err.Error(), "42501") {
		t.Fatal("expected legacy claim rejection", err)
	}
	check(t, r.QueryRow(ctx, `select event_id,generation from run.pick(null,$1,$2::jsonb||'{"DM":true,"TurnVersion":2}')`, worker, cfg.Dispatch).Scan(&event, &gen))
	check(t, r.QueryRow(ctx, "select rid,run_gen from run.admit_dm($1,$2,$3,$4)", event, worker, gen, account).Scan(&rid, &epoch))
	op := fixture(t, "select operation_key from run.effects where current_approval_id='"+aid+"'")
	consume := func() string {
		var result string
		if err := r.QueryRow(ctx, "select run.authorize_effect($1,$2,$3,$4,2)", rid, worker, epoch, op).Scan(&result); err != nil {
			return "rejected"
		}
		return result
	}
	results := make(chan string, 2)
	for range 2 {
		go func() { results <- consume() }()
	}
	first, second := <-results, <-results
	if !(first == "consumed" && second == "reused" || second == "consumed" && first == "reused") {
		t.Fatal(first, second)
	}
	fixture(t, "update app.approvals set expires_at=clock_timestamp() where id='"+aid+"'")
	if consume() != "waiting" || fixture(t, "select count(*),count(consumed_at),count(distinct effect_id) from app.approvals where requested_by='"+bot+"'") != "2|1|1" {
		t.Fatal("permit not renewed")
	}
	if consume() != "rejected" {
		t.Fatal("old writer")
	}
}
