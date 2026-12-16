package live

import (
	"bufio"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"testing"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

const changeDelivery = "现在进度如何？核对新要求后用英文回复结果。"
const planQuestion = "帮我算一下 17 × 25，核对后把结果发给我。"
const planJSON = `{"schema_version":1,"task_id":null,"expected_task_revision":0,"expected_plan_revision":0,"reason":"按要求核对并回复","operations":[
 {"op":"insert","after_step_id":null,"step":{"step_id":"source","title":"核对原始算式","status":"completed","evidence_refs":[{"kind":"input"}]}},
 {"op":"insert","after_step_id":"source","step":{"step_id":"compute","title":"计算并核对乘积","status":"in_progress"}},
 {"op":"insert","after_step_id":"compute","step":{"step_id":"send","title":"发送计算结果","status":"pending"}}
]}`

func planSetup(t *testing.T, cmd string) (client, string, string, map[string]string) {
	t.Helper()
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	if os.Getenv("HISUDA_LIVE") != "" {
		t.Fatal("controlled session only")
	}
	if mode := os.Getenv("WEB_SESSION"); mode != "" {
		if mode != "tasks" && mode != "task-preview" {
			t.Fatal("unrecognized task browser mode")
		}
		root, e := filepath.Abs("../../web/dist")
		check(t, e)
		t.Setenv("HISUDA_WEB_ROOT", root)
	}
	p := &computation{}
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.OutputMode == "task_plan" {
			if len(s.ToolSpecs) != 1 || s.ToolSpecs[0].Name != "UpdateTaskPlan" {
				t.Error("missing plan tool")
			}
			return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{Name: "UpdateTaskPlan", ID: "plan_" + s.RequestID, Arguments: cmd}}
		}
		r := workReply(s)
		if s.Messages[0].Content == changeDelivery && len(s.Messages) == 2 {
			r.Call.Arguments = `{"body":"已记录新要求，计算仍需批准。","amend":true}`
		} else if s.Messages[0].Content == planQuestion && len(s.Messages) == 2 && strings.Contains(s.Messages[1].Content, changeDelivery) && strings.Contains(s.Messages[1].Content, "425") {
			r.Call.Arguments = `{"body":"FOUR HUNDRED TWENTY FIVE"}`
		} else if s.Messages[0].Content != planQuestion && len(s.Messages) == 2 {
			r.Call.Arguments = `{"body":"已核对算式，等待你批准计算。","amend":false}`
		}
		return r
	}}, "publish_complete", func(d *runtime.Database) { d.AsyncMultiply = p.start })
	email, pass := random()[:20]+"@example.invalid", random()
	c.register(t, email, pass)
	var row botResult
	read(t, c.call(t, bots, random(), `{"version":1,"name":"hisuda"}`, 201), &row)
	b := row.Bot
	fixture(t, "update app.bots set avatar='圆角方形/晴空蓝' where id='"+b.ID+"'")
	grantDM(t, b.ID)
	allowWork(t, b.ID, planQuestion)
	fixture(t, `update app.grants set actions=actions||array['task.plan','task.approve'],constraints=constraints||'{"approval_seconds":600,"proofs":{"source":{"kind":"input","title":"核对原始算式"},"compute":{"kind":"tool","title":"计算并核对乘积"},"send":{"kind":"delivery","title":"发送计算结果","updated_title":"按新要求发送结果"},"extra":{"kind":"check","title":"补充检查"}}}',revision=revision+1 where constraints->>'bot'='`+b.ID+`'`)
	path := "/api/rooms/" + b.DM + "/messages"
	postText(t, c, path, planQuestion)
	waitValue(t, "select count(*) from run.runs r join run.sessions s on s.id=r.session_id where s.bot_id='"+b.ID+"' and r.state<>'active'", "1")
	id := fixture(t, "select id from run.tasks where owner_bot_id='"+b.ID+"'")
	return c, path, id, map[string]string{"bot": b.ID, "email": email, "password": pass, "url": c.url, "mode": os.Getenv("WEB_SESSION")}
}
func TestT1004(t *testing.T) {
	c, path, id, credentials := planSetup(t, planJSON)
	if id == "" {
		t.Fatal("plan missing", fixture(t, "select state,phase from run.runs;select entry_kind,body#>>'{message,content}' from run.history_entries where entry_kind='tool_result'"))
	}
	where := "id='" + id + "'"
	waitValue(t, "select wait_spec->>'reason' from run.tasks where "+where, "approval")
	key := "/api/tasks/" + id
	var state struct {
		Task     int64  `json:"task_revision"`
		Plan     int    `json:"plan_revision"`
		Done     int    `json:"completed_steps"`
		Approval string `json:"approval_id"`
		Cursor   string `json:"progress_cursor"`
	}
	before := fixture(t, "select revision,updated_at,checkpoint from run.tasks where "+where)
	read(t, c.call(t, key+"/progress", "", "", 200), &state)
	if state.Done != 1 || state.Plan != 1 || state.Cursor == "" || state.Approval == "" {
		t.Fatal("initial projection", state)
	}
	if fixture(t, "select revision,updated_at,checkpoint from run.tasks where "+where) != before {
		t.Fatal("progress mutated task")
	}
	outsider := separate(t, c)
	outsider.register(t, random()[:20]+"@example.invalid", random())
	outsider.expect(t, key+"/progress", "", "", 404)
	if os.Getenv("WEB_SESSION") != "" {
		web := c.call(t, "/", "", "", 200)
		spki := sha256.Sum256(web.TLS.PeerCertificates[0].RawSubjectPublicKeyInfo)
		web.Body.Close()
		credentials["pin"] = base64.StdEncoding.EncodeToString(spki[:])
		credentials["task"] = id
		data, e := json.Marshal(credentials)
		check(t, e)
		dir := os.Getenv("HISUDA_TEST_DIR")
		check(t, os.WriteFile(filepath.Join(dir, "browser.json"), data, 0600))
		stop := make(chan os.Signal, 1)
		signal.Notify(stop, syscall.SIGTERM, os.Interrupt)
		defer signal.Stop(stop)
		t.Logf("Browser ready %s pid=%d dir=%s", c.url, os.Getpid(), dir)
		<-stop
		if os.Getenv("WEB_SESSION") == "tasks" {
			waitValue(t, "select state from run.tasks where "+where, "succeeded")
			if fixture(t, "select count(*) from app.reservations where state='settled' and root_id=(select root_id from run.tasks where "+where+")") != "3" ||
				fixture(t, "select count(*) from app.reservations where state='settled'") != "4" {
				t.Fatal("progress triggered an inference")
			}
		}
		return
	}
	postText(t, c, path, "现在进度怎么样？")
	waitValue(t, "select count(*) from app.messages where sender_kind='bot'", "1")
	if fixture(t, "select revision,updated_at,checkpoint from run.tasks where "+where) != before {
		t.Fatal("chat mutated task")
	}
	pool := runtimePool(t)
	a := strings.Split(fixture(t, "select r.id,r.claim_owner,r.claim_generation,f.request_id,f.call_id from run.runs r join run.effects f on f.originating_run_id=r.id where f.task_id='"+id+"' and f.tool_name='UpdateTaskPlan'"), "|")
	var replay bool
	args := []any{a[0], a[1], a[2], a[3], a[4]}
	q := "select (run.update_plan($1,$2,$3,$4,$5,$6)->>'replayed')::bool"
	check(t, pool.QueryRow(t.Context(), q, append(args, planJSON)...).Scan(&replay))
	if !replay {
		t.Fatal("not replay")
	}
	if _, e := pool.Exec(t.Context(), q, append(args, strings.Replace(planJSON, "核对原始算式", "其他", 1))...); e == nil {
		t.Fatal("payload conflict")
	}
	pause := fmt.Sprintf(`{"version":1,"expected_revision":%d}`, state.Task)
	k := random()
	c.expect(t, key+"/pause", k, pause, 200)
	c.expect(t, key+"/pause", k, pause, 200)
	c.expect(t, key+"/pause", random(), pause, 409)
	rev := state.Task + 1
	c.expect(t, key+"/resume", random(), fmt.Sprintf(`{"version":1,"expected_revision":%d,"pause_revision":%d}`, rev, rev), 200)
	c.expect(t, "/api/approvals/"+state.Approval+"/decision", random(), `{"version":1,"decision":"approve","expected_revision":1}`, 200)
	waitValue(t, "select state from run.tasks where "+where, "succeeded")
	read(t, c.call(t, key+"/progress", "", "", 200), &state)
	if state.Done != 3 || state.Plan != 3 {
		t.Fatal("completion evidence", state)
	}
}

func TestPlanRejections(t *testing.T) {
	for _, tc := range []struct{ old, change, code string }{
		{`"expected_task_revision":0`, `"expected_task_revision":1`, "task_revision_conflict"},
		{`"expected_plan_revision":0`, `"expected_plan_revision":2`, "plan_revision_conflict"},
		{`"step_id":"send"`, `"step_id":"compute"`, "step_id_conflict"},
		{`"after_step_id":"compute"`, `"after_step_id":"ghost"`, "unknown_step"},
		{`"status":"pending"`, `"status":"completed"`, "completion_evidence_required"},
		{`"status":"pending"`, `"status":"pending","completed_units":1`, "invalid_progress_count"},
		{`"status":"pending"`, `"status":"pending","verification_level":"observed"`, "invalid_plan_operations"},
		{`"status":"pending"`, `"status":"failed","status":"pending"`, "invalid_plan_operations"},
		{"发送计算结果", "其他私聊内容", "plan_disclosure_denied"},
		{`"after_step_id":"compute"`, `"after_step_id":true`, "invalid_plan_operations"},
		{`"schema_version":1`, `"schema_version":2`, "unsupported_plan_schema"},
	} {
		t.Run(tc.code, func(t *testing.T) {
			_, _, id, cred := planSetup(t, strings.Replace(planJSON, tc.old, tc.change, 1))
			if id != "" {
				t.Fatal("partial plan committed")
			}
			q := "select h.body#>>'{message,content}' from run.history_entries h join run.sessions s on s.id=h.session_id where entry_kind='tool_result' and s.bot_id='" + cred["bot"] + "'"
			if !strings.Contains(fixture(t, q), tc.code) {
				t.Fatal("no typed rejection", fixture(t, q))
			}
			if fixture(t, "select count(*) from run.effects f join run.sessions s on s.id=f.session_id where s.bot_id='"+cred["bot"]+"' and f.kind='tool'") != "0" {
				t.Fatal("effect escaped rollback")
			}
		})
	}
}

func TestPlanControls(t *testing.T) {
	c, _, id, _ := planSetup(t, planJSON)
	q := " from run.tasks where id='" + id + "'"
	rev := fixture(t, "select revision"+q)
	path := "/api/tasks/" + id
	c.expect(t, path+"/events?last_event_id=1.1.invalid", "", "", 410)
	k := random()
	body := `{"version":1,"expected_revision":` + rev + `}`
	c.expect(t, path+"/cancel", k, body, 200)
	c.expect(t, path+"/cancel", k, body, 200)
	c.expect(t, path+"/pause", k, body, 409)
	if fixture(t, "select state,cancel_epoch"+q) != "cancelled|1" {
		t.Fatal("not fenced")
	}
	if fixture(t, "select count(*) from app.approvals p join run.effects f on f.id=p.effect_id where f.task_id='"+id+"' and p.state='revoked' and f.dispatch_generation=0") != "1" {
		t.Fatal("pending approval survived stop")
	}
	c.expect(t, path+"/progress", "", "", 200)
}

func TestPlanOperations(t *testing.T) {
	_, _, id, _ := planSetup(t, planJSON)
	// Exercise the internal reducer under the same row lock. No fixture update survives this transaction.
	apply := func(batch string) string {
		return "select run.apply_task_plan(t,jsonb_build_object('schema_version',1,'task_id',t.id,'expected_task_revision',t.revision,'expected_plan_revision',t.checkpoint#>'{plan,revision}','reason','调整顺序','operations','" + batch + "'::jsonb),false) from run.tasks t where id='" + id + "' for update;"
	}
	batch := `[{"op":"insert","after_step_id":"source","step":{"step_id":"extra","title":"补充检查","status":"in_progress"}},{"op":"move","step_id":"compute","after_step_id":null},{"op":"update","step_id":"source","changes":{"status":"skipped","evidence_refs":[]}},{"op":"update","step_id":"send","changes":{"status":"failed"}}]`
	same := `[{"op":"update","step_id":"send","changes":{"status":"failed"}}]`
	remove := `[{"op":"remove","step_id":"extra"}]`
	reuse := "do $$ begin " + strings.Replace(apply(batch), "select run.apply_task_plan", "perform run.apply_task_plan", 1) + " raise exception 'reused retired step'; exception when sqlstate 'HP007' then null; end $$;"
	stale := "do $$ begin " + strings.Replace(strings.Replace(apply(same), "select run.apply_task_plan", "perform run.apply_task_plan", 1), "'expected_plan_revision',t.checkpoint#>'{plan,revision}'", "'expected_plan_revision',1", 1) + " raise exception 'stale plan accepted'; exception when sqlstate 'HP002' then null; end $$;"
	got := fixture(t, "begin;"+apply(batch)+apply(same)+apply(remove)+reuse+stale+"select checkpoint#>>'{plan,revision}',checkpoint#>>'{plan,steps,0,step_id}',checkpoint#>>'{plan,retired_step_ids,0}',app.task_public(t)->>'completed_steps' from run.tasks t where t.id='"+id+"';rollback;")
	if !strings.Contains(got, `"applied": false`) || !strings.HasSuffix(got, "3|compute|extra|0") {
		t.Fatal("plan operation revisions", got)
	}
}

func TestPlanAmend(t *testing.T) {
	c, path, id, _ := planSetup(t, planJSON)
	q := " from run.tasks where id='" + id + "'"
	approval := func() string { return fixture(t, "select wait_spec->>'approval'"+q) }
	first := approval()
	msg := postText(t, c, path, changeDelivery)
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+msg.ID+"' and sender_kind='bot'", "1")
	if got := fixture(t, "select checkpoint->>'constraint_revision',checkpoint#>>'{plan,revision}',checkpoint#>>'{plan,adjusted}',checkpoint#>>'{plan,steps,2,title}'"+q); got != "2|2|true|按新要求发送结果" {
		t.Fatal("missing change", got)
	}
	next := approval()
	if next == first || fixture(t, "select count(*) from app.approvals a join app.approvals b on a.effect_id=b.effect_id where a.id='"+first+"' and b.id='"+next+"' and a.state='revoked' and b.state='pending' and b.expires_at<=a.expires_at") != "1" {
		t.Fatal("approval binding")
	}
	const yes = `{"version":1,"decision":"approve","expected_revision":1}`
	c.expect(t, "/api/approvals/"+first+"/decision", random(), yes, 409)
	c.expect(t, "/api/approvals/"+next+"/decision", random(), yes, 200)
	waitValue(t, "select state"+q, "succeeded")
	if fixture(t, "select count(*) from app.messages where reply_to_id=(select (goal->>'source')::uuid"+q+") and body='FOUR HUNDRED TWENTY FIVE'") != "1" || fixture(t, "select checkpoint#>>'{plan,revision}'"+q) != "4" {
		t.Fatal("stale response")
	}
}

func TestPlanStream(t *testing.T) {
	c, path, id, account := planSetup(t, planJSON)
	key := "/api/tasks/" + id + "/"
	var state struct {
		Task   int64  `json:"task_revision"`
		Cursor string `json:"progress_cursor"`
	}
	read(t, c.call(t, key+"progress", "", "", 200), &state)
	room := snapshotOf(t, c, path)
	for cursor, want := range map[string]int{state.Cursor: 200, room.Cursor: 410} {
		req, e := http.NewRequestWithContext(t.Context(), "GET", c.url+key+"progress", nil)
		check(t, e)
		req.Header.Set("Snapshot-Cursor", cursor)
		req.Header.Set("Origin", c.url)
		res, e := c.Do(req)
		check(t, e)
		res.Body.Close()
		if res.StatusCode != want {
			t.Fatalf("task snapshot cursor expected %d, got %d", want, res.StatusCode)
		}
	}
	c.expect(t, key+"progress?progress_cursor=invalid", "", "", 403)
	events(t, c, key, room.Cursor, 410).Body.Close()
	events(t, c, path, state.Cursor, 410).Body.Close()
	r := events(t, c, key, state.Cursor, 200)
	defer r.Body.Close()
	pause := fmt.Sprintf(`{"version":1,"expected_revision":%d}`, state.Task)
	c.expect(t, key+"pause", random(), pause, 200)
	scan := bufio.NewScanner(r.Body)
	var cursor string
	for scan.Scan() {
		line := scan.Text()
		if strings.HasPrefix(line, "id: ") {
			cursor = strings.TrimPrefix(line, "id: ")
		}
		if !strings.HasPrefix(line, "data: ") {
			continue
		}
		var got struct {
			Paused bool
			Task   int64 `json:"task_revision"`
			Plan   int   `json:"plan_revision"`
		}
		check(t, json.Unmarshal([]byte(strings.TrimPrefix(line, "data: ")), &got))
		if !got.Paused || got.Task != state.Task+1 || got.Plan != 1 || strings.Contains(line, "args_ref") || strings.Contains(line, "checkpoint") || strings.Contains(line, "grant") {
			t.Fatal("unsafe or stale progress")
		}
		break
	}
	if cursor == "" || cursor == state.Cursor {
		t.Fatal("no task event")
	}
	fixture(t, "update app.grants set revoked_at=clock_timestamp() where constraints->>'bot'='"+account["bot"]+"'")
	c.expect(t, key+"progress", "", "", 403)
	events(t, c, key, cursor, 403).Body.Close()
	tail, err := io.ReadAll(r.Body)
	check(t, err)
	if strings.Contains(string(tail), "data: ") {
		t.Fatal("events after revocation")
	}
}

func TestPlanConcurrent(t *testing.T) {
	c, _, id, _ := planSetup(t, planJSON)
	where := " from run.tasks where id='" + id + "'"
	rev := fixture(t, "select revision"+where)
	body := `{"version":1,"expected_revision":` + rev + `}`
	results := make(chan int, 2)
	start := make(chan struct{})
	for _, op := range []string{"pause", "cancel"} {
		go func() { <-start; results <- decision(t, c, "/api/tasks/"+id+"/"+op, random(), body) }()
	}
	close(start)
	a, b := <-results, <-results
	if !(a == 200 && b == 409 || b == 200 && a == 409) {
		t.Fatal("concurrent controls", a, b)
	}
	if fixture(t, "select (revision="+rev+"+1),checkpoint#>>'{plan,revision}',checkpoint->>'constraint_revision'"+where) != "t|1|1" {
		t.Fatal("concurrent plan overwrite")
	}
}

func TestPlanCapacity(t *testing.T) {
	for _, n := range []int{81, 129} {
		t.Run(fmt.Sprint(n), func(t *testing.T) {
			operations := make([]string, n)
			for i := range n {
				operations[i] = fmt.Sprintf(`{"op":"insert","after_step_id":null,"step":{"step_id":"step_%d","title":"核对","status":"pending"}}`, i)
			}
			cmd := strings.Split(planJSON, "[")[0] + "[" + strings.Join(operations, ",") + "]}"
			c, _, id, account := planSetup(t, cmd)
			if n > 128 {
				if id != "" || fixture(t, "select count(*) from run.history_entries h join run.sessions s on s.id=h.session_id where s.bot_id='"+account["bot"]+"' and entry_kind='tool_result' and h.body#>>'{message,content}' like '%plan_capacity_exceeded%'") != "1" {
					t.Fatal("capacity guard")
				}
				return
			}
			var progress struct {
				Steps []struct {
					ID string `json:"step_id"`
				}
			}
			if id == "" {
				t.Fatal("valid long plan rejected")
			}
			read(t, c.call(t, "/api/tasks/"+id+"/progress", "", "", 200), &progress)
			if len(progress.Steps) != n || progress.Steps[0].ID != "step_80" {
				t.Fatal("plan truncated")
			}
		})
	}
}
