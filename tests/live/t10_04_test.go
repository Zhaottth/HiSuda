package live

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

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
	return planProcess(t, cmd, (&computation{}).start, nil)
}

func planProcess(t *testing.T, cmd string, start runtime.StartMultiply, beforePost func(string)) (client, string, string, map[string]string) {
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
	}}, "publish_complete", func(d *runtime.Database) { d.AsyncMultiply = start })
	email, pass := random()[:20]+"@example.invalid", random()
	c.register(t, email, pass)
	var row botResult
	read(t, c.call(t, bots, random(), `{"version":1,"name":"hisuda"}`, 201), &row)
	b := row.Bot
	fixture(t, "update app.bots set avatar='圆角方形/晴空蓝' where id='"+b.ID+"'")
	grantDM(t, b.ID)
	allowWork(t, b.ID, planQuestion)
	fixture(t, `update app.grants set actions=actions||array['task.plan','task.approve'],constraints=constraints||'{"approval_seconds":600,"proofs":{"source":{"kind":"input","title":"核对原始算式"},"compute":{"kind":"tool","title":"计算并核对乘积"},"send":{"kind":"delivery","title":"发送计算结果","updated_title":"按新要求发送结果"},"extra":{"kind":"check","title":"补充检查"}}}',revision=revision+1 where constraints->>'bot'='`+b.ID+`'`)
	if beforePost != nil {
		beforePost(b.ID)
	}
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

// T11 尚未接线。在专库把真实等待任务放到分支下，保留其效果、审批和原调用。
type stopTree struct {
	root, top, branch, sibling, leaf string
}

func branchFixture(t *testing.T, leaf string) stopTree {
	t.Helper()
	ids := strings.Split(fixture(t, "select root_id,uuidv7(),uuidv7(),uuidv7() from run.tasks where id='"+leaf+"'"), "|")
	if len(ids) != 4 {
		t.Fatal("missing work task")
	}
	tree := stopTree{ids[0], ids[1], ids[2], ids[3], leaf}
	fixture(t, fmt.Sprintf(`begin;
	update run.tasks set kind='child' where id='%[5]s';
	insert into run.tasks(id,tenant_id,root_id,parent_id,owner_bot_tenant_id,owner_bot_id,session_id,
	kind,goal,constraints,authority_ref,state,checkpoint,request_hash,deadline)
	select x.id,t.tenant_id,t.root_id,x.parent,t.tenant_id,t.owner_bot_id,t.session_id,
	x.kind,t.goal,t.constraints,t.authority_ref,'running',t.checkpoint,t.request_hash,t.deadline
	from run.tasks t cross join (values ('%[2]s'::uuid,null::uuid,'work'),('%[3]s','%[2]s','child'),('%[4]s','%[2]s','child')) x(id,parent,kind)
	where t.id='%[5]s';
	insert into app.visible_streams(tenant_id,kind,resource_id)
	select tenant_id,'task',id from run.tasks where root_id='%[1]s' and id<>'%[5]s';
	update run.tasks set parent_id='%[3]s' where id='%[5]s';
	insert into run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,payload,payload_hash,state,available_at,claim_owner,claim_until,claim_generation)
	select t.tenant_id,t.root_id,t.id,t.tenant_id,t.owner_bot_id,'runtime','task','assignment',t.id||'/'||s,
	'{"schema_version":1}',encode(sha256(convert_to('{"schema_version": 1}','UTF8')),'hex'),s,t.deadline,
	case when s='claimed' then uuidv7() end,case when s='claimed' then t.deadline end,case when s='claimed' then 1 else 0 end
	from run.tasks t cross join unnest(array['ready','claimed','parked']) s where t.id in ('%[4]s','%[5]s');
	commit;`, tree.root, tree.top, tree.branch, tree.sibling, tree.leaf))
	return tree
}

func stopCheck(t *testing.T, query, want string) {
	t.Helper()
	if got := fixture(t, query); got != want {
		t.Errorf("got %q, want %q for %s", got, want, query)
	}
}

func TestTaskStopScope(t *testing.T) {
	const body = `{"version":1,"expected_revision":1}`
	t.Run("inspection", func(t *testing.T) { testInspectionStop(t, false) })
	t.Run("inspection_race", func(t *testing.T) { testInspectionStop(t, true) })
	t.Run("dispatching", testStopDispatch)
	t.Run("completion", testStopCompletion)
	t.Run("unknown", testUnknownStop)
	t.Run("v1_leaf", func(t *testing.T) {
		c, _, id, _ := planSetup(t, planJSON)
		tree := branchFixture(t, id)
		path := "/api/tasks/" + tree.sibling
		c.expect(t, path+"/cancel", "", body, 422)
		for _, extra := range []string{`"scope":"root"`, `"cascade":true`, `"pause_revision":1`, `"source":"inspection"`, `"expected_revision":1`} {
			c.expect(t, path+"/cancel", random(), strings.TrimSuffix(body, "}")+","+extra+"}", 422)
		}
		c.expect(t, path+"/cancel", random(), `{"version":2,"expected_revision":1}`, 422)
		c.expect(t, path+"/resume", random(), body, 422)
		c.expect(t, path+"/cancel", random(), `{"version":1,"expected_revision":2}`, 409)
		// 独立注册的合成主体只有自己租户的控制权。
		other := separate(t, c)
		other.register(t, random()[:20]+"@example.invalid", random())
		bot := other.create(t, random()).Bot.ID
		fixture(t, "update app.grants set actions=actions||array['task.plan'] where tenant_id=(select tenant_id from app.bots where id='"+bot+"')")
		other.expect(t, path+"/cancel", random(), body, 404)
		key := random()
		c.expect(t, path+"/cancel", key, body, 200)
		c.expect(t, "/api/tasks/"+tree.branch+"/cancel", key, body, 409)
		c.expect(t, path+"/cancel", key, `{"version":1,"expected_revision":2}`, 409)
		stopCheck(t, "select count(*) from run.tasks where root_id='"+tree.root+"' and cancel_epoch=0", "3")
		stopCheck(t, "select state,cancel_epoch from run.tasks where id='"+tree.sibling+"'", "cancelled|1")
		stopCheck(t, "select count(*) from run.events where task_id='"+id+"' and state in ('ready','claimed','parked')", "3")
		fixture(t, "update app.rooms set revision=revision+1 where id=(select (authority_ref->>'room')::uuid from run.tasks where id='"+id+"')")
		c.expect(t, path+"/cancel", key, body, 404)
	})
	t.Run("root", func(t *testing.T) {
		c, _, id, _ := planSetup(t, planJSON)
		tree := branchFixture(t, id)
		c.expect(t, "/api/tasks/"+tree.branch+"/cancel", random(), body, 200)
		path := "/api/tasks/" + tree.top + "/cancel"
		var result struct{ Scope string }
		read(t, c.call(t, path, random(), body, 200), &result)
		if result.Scope != "root" {
			t.Fatal("wrong scope")
		}
		stopCheck(t, "select state,cancel_epoch from run.root_scopes where id='"+tree.root+"'", "cancelled|1")
		stopCheck(t, "select count(*) from run.tasks where root_id='"+tree.root+"' and state='cancelled' and cancel_epoch=1", "4")
		stopCheck(t, "select count(*) from run.events where root_id='"+tree.root+"' and state in ('ready','claimed','parked')", "0")
		stopCheck(t, "select count(*) from app.visible_events where stream_id in (select id from run.tasks where root_id='"+tree.root+"') and payload->>'task_state'='cancelled'", "4")
	})
	t.Run("subtree", func(t *testing.T) {
		c, _, id, _ := planSetup(t, planJSON)
		tree := branchFixture(t, id)
		path := "/api/tasks/" + tree.branch + "/cancel"
		key := random()
		var first, again json.RawMessage
		read(t, c.call(t, path, key, body, 200), &first)
		read(t, c.call(t, path, key, body, 200), &again)
		if string(first) != string(again) {
			t.Fatal("receipt changed")
		}
		c.expect(t, path, random(), body, 200)
		stopCheck(t, "select count(*) from run.events where task_id='"+tree.branch+"' and kind='cancel'", "1")
		stopCheck(t, "select state,cancel_epoch from run.root_scopes where id='"+tree.root+"'", "active|0")
		stopCheck(t, "select count(*) from run.tasks where root_id='"+tree.root+"' and state='cancelled' and cancel_epoch=1", "2")
		stopCheck(t, "select count(*) from run.tasks where id in ('"+tree.sibling+"','"+tree.top+"') and state='running' and revision=1 and cancel_epoch=0", "2")
		stopCheck(t, "select count(*) from run.events where task_id='"+id+"' and state='dead' and claim_owner is null and claim_until is null", "3")
		stopCheck(t, "select count(*) from run.events where task_id='"+tree.sibling+"' and state in ('ready','claimed','parked')", "3")
		stopCheck(t, "select f.state,p.state from run.effects f join app.approvals p on p.id=f.current_approval_id where f.task_id='"+id+"'", "cancelled|revoked")
	})
	var prior client
	var retryPath, retryKey string
	var original json.RawMessage
	t.Run("in_flight", func(t *testing.T) {
		p := &computation{delayed: true, release: make(chan struct{})}
		c, _, id, _ := planProcess(t, planJSON, p.start, nil)
		release := sync.OnceFunc(func() { close(p.release) })
		defer release()
		approvePlan(t, c, id)
		waitValue(t, "select state from run.tasks where id='"+id+"'", "waiting")
		tree := branchFixture(t, id)
		charges := "select count(*),sum(consumed_amount) from app.reservations where root_id='" + tree.root + "'"
		before := fixture(t, charges)
		prior, retryPath, retryKey = c, "/api/tasks/"+tree.branch+"/cancel", random()
		read(t, c.call(t, retryPath, retryKey, body, 200), &original)
		var receipt struct {
			Outstanding int
			Stop        struct {
				Status     string
				Unresolved []struct{ Effect, State string }
			} `json:"stop_receipt"`
		}
		check(t, json.Unmarshal(original, &receipt))
		if receipt.Outstanding != 1 {
			t.Errorf("outstanding=%d, want 1", receipt.Outstanding)
		}
		stopCheck(t, "select state,cancel_requested_at is not null from run.effects where task_id='"+id+"' and external_ref is not null", "pending|t")
		f := strings.Split(fixture(t, "select id,dispatch_owner,dispatch_generation,external_ref from run.effects where task_id='"+id+"' and state='pending'"), "|")
		if len(f) != 4 || receipt.Stop.Status != "accepted" || len(receipt.Stop.Unresolved) != 1 || receipt.Stop.Unresolved[0].Effect != f[0] || receipt.Stop.Unresolved[0].State != "pending" {
			t.Fatal("missing pending receipt")
		}
		c.expect(t, retryPath, random(), body, 200)
		stopCheck(t, "select payload->>'outstanding' from run.events where task_id='"+tree.branch+"' and kind='cancel_observed'", "1")
		release()
		waitValue(t, "select state from run.effects where id='"+f[0]+"'", "succeeded")
		pool := runtimePool(t)
		var changed bool
		q := "select run.complete_task($1,$2,$3,$4,'succeeded',425)"
		check(t, pool.QueryRow(t.Context(), q, f[0], f[1], f[2], f[3]).Scan(&changed))
		if changed || p.starts.Load() != 1 {
			t.Fatal("repeated operation")
		}
		if _, err := pool.Exec(t.Context(), q, f[0], f[1], 0, f[3]); err == nil {
			t.Fatal("stale attempt")
		}
		stopCheck(t, "select state,cancel_epoch from run.tasks where id='"+id+"'", "cancelled|1")
		stopCheck(t, "select count(*) from run.events where task_id='"+id+"' and kind='operation_observation'", "1")
		stopCheck(t, "select count(*) from run.events where task_id='"+id+"' and kind='task_resume' and state in ('ready','claimed')", "0")
		stopCheck(t, charges, before)
	})
	if retryKey != "" {
		t.Run("restart", func(t *testing.T) {
			c := dmClient(t, controlledDM{reply: func(runtime.ModelSpec) runtime.ModelReply {
				t.Error("unexpected restart inference")
				return runtime.ModelReply{}
			}}, "publish_complete")
			c.Jar = prior.Jar
			var replay json.RawMessage
			read(t, c.call(t, retryPath, retryKey, body, 200), &replay)
			if string(replay) != string(original) {
				t.Fatal("lost stop receipt")
			}
			var latest struct {
				Outstanding int
				Stop        struct{ Status string } `json:"stop_receipt"`
			}
			read(t, c.call(t, retryPath, random(), body, 200), &latest)
			if latest.Outstanding != 0 || latest.Stop.Status != "cancelled" {
				t.Fatal("late evidence missing after restart")
			}
		})
	}
}

func approvePlan(t *testing.T, c client, id string) {
	t.Helper()
	aid := fixture(t, "select wait_spec->>'approval' from run.tasks where id='"+id+"'")
	c.expect(t, "/api/approvals/"+aid+"/decision", random(), `{"version":1,"expected_revision":1,"decision":"approve"}`, 200)
}

func testStopDispatch(t *testing.T) {
	// 受控故障点在提交派发证据之后、取得句柄之前。不能从断连推断未执行。
	entered, finished := make(chan struct{}), make(chan struct{})
	c, _, id, _ := planProcess(t, planJSON, func(ctx context.Context, _, _ int64) (runtime.ProcessHandle, error) {
		close(entered)
		<-ctx.Done()
		close(finished)
		return runtime.ProcessHandle{}, ctx.Err()
	}, nil)
	approvePlan(t, c, id)
	select {
	case <-entered:
	case <-time.After(5 * time.Second):
		t.Fatal("no dispatch")
	}
	q := " from run.effects where task_id='" + id + "' and tool_name='multiply_integers'"
	stopCheck(t, "select state,dispatch_generation"+q, "dispatching|1")
	rev := fixture(t, "select revision from run.tasks where id='"+id+"'")
	var result struct{ Outstanding int }
	read(t, c.call(t, "/api/tasks/"+id+"/cancel", random(), `{"version":1,"expected_revision":`+rev+"}", 200), &result)
	if result.Outstanding != 1 {
		t.Fatal("unconfirmed attempt lost")
	}
	select {
	case <-finished:
	case <-time.After(3 * time.Second):
		t.Fatal("worker did not observe stop")
	}
	stopCheck(t, "select state,dispatch_generation,dispatch_owner is null,cancel_requested_at is not null"+q, "unknown|1|t|t")
	stopCheck(t, "select count(*) from run.runs where task_id='"+id+"' and state='cancelled'", "1")
}

func testUnknownStop(t *testing.T) {
	p := &computation{mode: "unknown"}
	c, _, id, _ := planProcess(t, planJSON, p.start, nil)
	approvePlan(t, c, id)
	q := " from run.tasks where id='" + id + "'"
	waitValue(t, "select wait_spec->>'reason'"+q, "verification_required")
	rev := fixture(t, "select revision"+q)
	fact := "select id,dispatch_generation,receipt from run.effects where task_id='" + id + "' and state='unknown'"
	before := fixture(t, fact)
	var got struct{ Outstanding int }
	read(t, c.call(t, "/api/tasks/"+id+"/cancel", random(), `{"version":1,"expected_revision":`+rev+"}", 200), &got)
	if got.Outstanding != 1 || p.starts.Load() != 1 || before == "" {
		t.Fatal("unresolved effect missing")
	}
	stopCheck(t, fact, before)
	stopCheck(t, "select count(*) from run.effects where task_id='"+id+"' and state='unknown' and cancel_requested_at is not null", "1")
	// 受控补证模拟已转 unknown 后才收到原算术结果，保留原状态供核实。
	f := strings.Split(fixture(t, "select id,continuation_state->>'owner',dispatch_generation,external_ref from run.effects where task_id='"+id+"' and state='unknown'"), "|")
	if len(f) != 4 {
		t.Fatal("unknown handle missing")
	}
	pool := runtimePool(t)
	for _, want := range []bool{true, false} {
		var wrote bool
		check(t, pool.QueryRow(t.Context(), "select run.complete_task($1,$2,$3,$4,'succeeded',425)", f[0], f[1], f[2], f[3]).Scan(&wrote))
		if wrote != want {
			t.Fatal("late proof deduplication")
		}
	}
	stopCheck(t, fact, before)
	stopCheck(t, "select count(*) from run.effects f,jsonb_array_elements(dispatch_evidence->'events') e where f.id='"+f[0]+"' and e->>'phase'='late' and e#>>'{proof,product}'='425'", "1")
	stopCheck(t, "select state,cancel_epoch"+q, "cancelled|1")
}

func testStopCompletion(t *testing.T) {
	// 真进程先返回及与停止同时返回，结果只能按已提交的版本推进。
	for _, race := range []bool{false, true} {
		t.Run(fmt.Sprintf("race_%t", race), func(t *testing.T) {
			p := &computation{delayed: true, release: make(chan struct{})}
			c, _, id, _ := planProcess(t, planJSON, p.start, nil)
			release := sync.OnceFunc(func() { close(p.release) })
			defer release()
			approvePlan(t, c, id)
			q := " from run.tasks where id='" + id + "'"
			waitValue(t, "select state"+q, "waiting")
			body := `{"version":1,"expected_revision":` + fixture(t, "select revision"+q) + "}"
			path := "/api/tasks/" + id + "/cancel"
			if !race {
				release()
				waitValue(t, "select state"+q, "succeeded")
			}
			done := make(chan int, 1)
			go func() { done <- decision(t, c, path, random(), body) }()
			release()
			status := <-done
			if status != 200 && !(race && status == 409) {
				t.Fatalf("unexpected result %d", status)
			}
			waitValue(t, "select state from run.effects where task_id='"+id+"' and external_ref is not null", "succeeded")
			if status == 409 {
				waitValue(t, "select state"+q, "succeeded")
			}
			state := fixture(t, "select state"+q)
			if state != "succeeded" && !(race && state == "cancelled") {
				t.Fatal("invalid final state", state)
			}
			var got struct {
				Stop struct{ Status string } `json:"stop_receipt"`
			}
			read(t, c.call(t, path, random(), body, 200), &got)
			if got.Stop.Status != state || p.starts.Load() != 1 {
				t.Fatal("terminal control disagreed with storage")
			}
			count := "0"
			if state == "succeeded" {
				count = "1"
			}
			stopCheck(t, "select count(*) from run.effects where task_id='"+id+"' and action='SendMessage' and state='succeeded'", count)
			stopCheck(t, "select count(*) from run.events where task_id='"+id+"' and kind='operation_observation'", "1")
			t.Logf("stop HTTP %d, task %s, tool succeeded once", status, state)
		})
	}
}

func testInspectionStop(t *testing.T, race bool) {
	// 明确的测试规则只授予该合成主体。普通 task.plan 不含巡检权。
	c, _, id, _ := planProcess(t, planJSON, (&computation{}).start, func(bot string) {
		fixture(t, `update app.grants set actions=actions||array['task.inspect.stop'],revision=revision+1,
		constraints=constraints||'{"inspection_stop":{"failure_key":"calculation/1/local/process_exit","minimum":2}}'
		where constraints->>'bot'='`+bot+"'")
	})
	tree := branchFixture(t, id)
	target := tree.sibling
	// 模拟已交接状态，保留真实的活动 Run、BotLease、Session 和 PostgreSQL 锁。
	rid := fixture(t, fmt.Sprintf(`begin;
	update run.events set state='done',claim_owner=null,claim_until=null where root_id='%[1]s' and kind='assignment' and state='claimed';
	update run.tasks set checkpoint=checkpoint||'{"progress_revision":4}' where id='%[2]s';
	insert into run.runs(tenant_id,root_id,session_id,task_id,event_refs,claim_generation,claim_until,
	session_writer_epoch,bot_lease_epoch,root_cancel_epoch,checkpoint)
	select t.tenant_id,t.root_id,t.session_id,t.id,array[e.id],7,t.deadline,s.writer_epoch+1,b.epoch+1,0,'{"schema_version":1}'
	from run.tasks t join run.sessions s on s.id=t.session_id join run.bot_leases b on b.bot_id=t.owner_bot_id
	join run.events e on e.task_id=t.id and e.kind='assignment' and e.state='done'
	where t.id='%[2]s' returning id;
	update run.bot_leases b set owner_run_id=a.id,epoch=a.bot_lease_epoch,expires_at=a.claim_until
	from run.runs a join run.sessions s on s.id=a.session_id where b.bot_id=s.bot_id and a.task_id='%[2]s';
	update run.sessions s set writer_owner=a.id,writer_epoch=a.session_writer_epoch,writer_until=a.claim_until
	from run.runs a where s.id=a.session_id and a.task_id='%[2]s';
	commit;`, tree.root, target))
	pool := runtimePool(t)
	var role string
	check(t, pool.QueryRow(t.Context(), "select current_user").Scan(&role))
	if role != "hisuda_runtime" {
		t.Fatal("wrong role")
	}
	stopCheck(t, `select has_function_privilege('hisuda_api','app.stop_inspected(uuid,bytea,uuid)','execute'),
	has_function_privilege('hisuda_api','app.request_cancel(run.tasks)','execute'),
	has_function_privilege('hisuda_runtime','app.request_cancel(run.tasks)','execute'),
	has_function_privilege('hisuda_runtime','app.manage_task(bytea,uuid,text,text,bigint,bigint)','execute')`, "f|f|f|f")
	// 测试库登记许可，低权连接只拿一次性合成证明，不借用客户会话。
	type verifyStop func(string, ...string) string
	permitFor := func(bound, override string, expired bool) verifyStop {
		t.Helper()
		proof := sha256.Sum256([]byte(random()))
		permit := fixture(t, fmt.Sprintf(`with permit as (
		select t.*,jsonb_build_object('schema_version',1,'run','%s','generation',7,'task_revision',t.revision,
		'progress_revision',t.checkpoint->'progress_revision','grant_revision',g.revision,'cancel_epoch',t.cancel_epoch,
		'reason','repeated_tool_error','rule',g.constraints->'inspection_stop')||'%s'::jsonb as p
		from run.tasks t join app.grants g on g.id=(t.authority_ref->>'grant')::uuid where t.id='%s')
		insert into run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,payload,payload_hash,state,deadline)
		select tenant_id,root_id,id,tenant_id,owner_bot_id,'runtime','task_inspection','stop_permit','%x',p,
		encode(sha256(convert_to(p::text,'UTF8')),'hex'),'done',case when %t then clock_timestamp() else deadline end
		from permit returning id`, rid, override, bound, sha256.Sum256(proof[:]), expired))
		return func(task string, want ...string) string {
			t.Helper()
			var result string
			check(t, pool.QueryRow(t.Context(), `select coalesce(r#>>'{stop_receipt,status}',r->>'reason') from app.stop_inspected($1,$2,$3) r`, permit, proof[:], task).Scan(&result))
			if !slices.Contains(want, result) {
				t.Fatalf("inspection got %s, want %v", result, want)
			}
			return result
		}
	}
	issue := func(override string) verifyStop { return permitFor(target, override, false) }
	if !race {
		permitFor(tree.leaf, "{}", false)(tree.leaf, "stale")
		permitFor(tree.branch, "{}", false)(tree.branch, "denied")
		permitFor(target, "{}", true)(target, "expired")
		issue("{}")(tree.top, "target_mismatch")
		issue("{}")(target, "no_evidence")
		issue(`{"generation":6}`)(target, "stale")
		issue(`{"progress_revision":3}`)(target, "stale")
		issue(`{"reason":"silence"}`)(target, "denied")
		issue(`{"reason":"unknown"}`)(target, "denied")
		stopCheck(t, "select state,cancel_epoch from run.tasks where id='"+target+"'", "running|0")
		stopCheck(t, "select count(*) from run.events where task_id='"+target+"' and source='inspection_control' and kind='rejected'", "7")
	}
	fixture(t, `update run.tasks set checkpoint=jsonb_set(checkpoint,'{limits}',checkpoint->'limits'||
	'{"failure_key":"calculation/1/local/process_exit","failure_streak":2}'),revision=revision+1 where id='`+target+"'")
	ok := issue("{}")
	if race {
		// 同一目标两个独立控制键和巡检许可，只有一个能够推进取消代次。
		results := make(chan int, 2)
		start := make(chan struct{})
		for range 2 {
			go func() {
				<-start
				results <- decision(t, c, "/api/tasks/"+target+"/cancel", random(), `{"version":1,"expected_revision":2}`)
			}()
		}
		close(start)
		out := ok(target, "accepted", "stale")
		a, b := <-results, <-results
		if a != 200 || b != 200 {
			t.Fatal("simultaneous controls", a, b)
		}
		t.Logf("inspection %s, customer controls %d/%d", out, a, b)
	} else {
		ok(target, "accepted")
		ok(target, "accepted")
	}
	stopCheck(t, "select state,cancel_epoch from run.root_scopes where id='"+tree.root+"'", "active|0")
	stopCheck(t, "select state,cancel_epoch from run.tasks where id='"+target+"'", "cancelled|1")
	stopCheck(t, "select count(*) from run.tasks where root_id='"+tree.root+"' and cancel_epoch=0", "3")
	stopCheck(t, "select count(*) from run.events where task_id='"+target+"' and source in ('inspection_control','task_control') and kind='cancel'", "1")
	stopCheck(t, "select a.state,b.owner_run_id is null,s.writer_owner is null,b.epoch>a.bot_lease_epoch,s.writer_epoch>a.session_writer_epoch from run.runs a join run.sessions s on s.id=a.session_id join run.bot_leases b on b.bot_id=s.bot_id where a.id='"+rid+"'", "cancelled|t|t|t|t")
	stopCheck(t, "select active_admissions from run.dispatch_scopes where consumer='runtime' and tenant_id=(select tenant_id from run.tasks where id='"+target+"')", "0")
	c.expect(t, "/api/tasks/"+id+"/progress", "", "", 200)
	fixture(t, "update app.grants set revoked_at=clock_timestamp() where id=(select (authority_ref->>'grant')::uuid from run.tasks where id='"+target+"')")
	ok(target, "denied")
}
