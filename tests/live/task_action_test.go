package live

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
)

func TestTaskActionReceipt(t *testing.T) {
	t.Run("accepted", testActionStart)
	t.Run("amend_stop", testActionChange)
	t.Run("permission", testActionPermission)
	t.Run("silent", testActionQuiet)
	t.Run("queue", testActionQueue)
	t.Run("restart", testActionRestart)
	t.Run("change_during_decision", testActionRace)
	t.Run("combined", testActionCombined)
	t.Run("ambiguous", testActionAmbiguous)
	t.Run("invalid", testActionInvalid)
	t.Run("delegate", testActionDelegate)
	t.Run("controls", testActionControls)
	t.Run("claim", testActionClaim)
	t.Run("running", testActionRunning)
	t.Run("revoke_at_commit", testActionRevoke)
	t.Run("unavailable", func(t *testing.T) {
		c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
			if len(s.ToolSpecs) != 1 || s.ToolSpecs[0].Name != "TaskAction" {
				t.Error("missing task decision")
			}
			return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{Name: "TaskAction", ID: "call_one", Arguments: `{"task_description":"核对","actions":[{"op":"start"},{"op":"totop","result_of":0}],"reply":"已成功"}`}}
		}}, "publish_complete")
		path, bot := dmSetup(t, c)
		fixture(t, "update app.grants set actions=actions||array['task.action','task.plan','task.totop'],revision=revision+1 where constraints->>'bot'='"+bot+"'")
		input := postText(t, c, path, "核对，优先处理")
		waitValue(t, "select count(*) from run.runs where session_id=(select main_session_id from app.bots where id='"+bot+"') and state<>'active'", "1")
		stopCheck(t, "select body from app.messages where reply_to_id='"+input.ID+"'", "1. 当前无法受理这项工作。\n2. 前项未受理，未加急。")
		stopCheck(t, "select count(*) from run.tasks where owner_bot_id='"+bot+"'", "0")
	})
	// 中断保留 unknown 和额度占用，放在所有需要模型槽的场景之后。
	t.Run("native_frames", testActionFrames)
}

const actionStart = `{"task_description":"核对乘积","actions":[{"op":"start"},{"op":"totop","result_of":0}],"reply":"已受理这道算式，并已加急。"}`

const ordinaryStart = `{"task_description":"核对乘积","actions":[{"op":"start"}],"reply":"已受理。"}`

func enableAction(t *testing.T, bot, extra string) {
	t.Helper()
	allowWork(t, bot, planQuestion)
	fixture(t, `update app.grants set actions=actions||array['task.action','task.plan','task.approve'`+extra+`],constraints=constraints||'{"approval_seconds":600,"proofs":{"compute":{"kind":"tool","title":"核对乘积"},"send":{"kind":"delivery","title":"发送结果"}}}',revision=revision+1 where constraints->>'bot'='`+bot+"'")
}

func decisionReply(s runtime.ModelSpec, args string) runtime.ModelReply {
	return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "decision_" + s.RequestID, Name: "TaskAction", Arguments: args}}
}

func actionSession(t *testing.T, extra string) (client, string, string, *computation, chan string) {
	t.Helper()
	p := &computation{}
	replies := make(chan string, 12)
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.OutputMode == "task_act" || len(s.ToolSpecs) == 1 && s.ToolSpecs[0].Name == "SendMessage" {
			return workReply(s)
		}
		if len(s.ToolSpecs) != 1 || s.ToolSpecs[0].Name != "TaskAction" || s.OutputMode != "publish_complete" {
			t.Error("extra model step", s.OutputMode)
			return runtime.ModelReply{}
		}
		select {
		case r := <-replies:
			return decisionReply(s, r)
		default:
			t.Error("duplicate decision")
			return runtime.ModelReply{}
		}
	}}, "publish_complete", func(d *runtime.Database) { d.AsyncMultiply = p.start })
	path, bot := dmSetup(t, c)
	enableAction(t, bot, extra)
	return c, path, bot, p, replies
}

func replayDecision(t *testing.T, source string) {
	t.Helper()
	row := strings.Split(fixture(t, `select a.id,a.claim_owner,a.claim_generation,f.request_id,f.call_id,encode(sha256(convert_to(f.receipt::text,'UTF8')),'hex')
 from run.runs a join run.effects f on f.originating_run_id=a.id join app.dm_inputs i on i.origin=a.root_id
 where f.action='SendMessage' and f.kind='tool' and f.tool_name='SendMessage' and f.args_ref#>>'{call,Name}'='TaskAction' and i.source_id='`+source+"'"), "|")
	if len(row) != 6 {
		t.Fatal("missing sealed receipt")
	}
	for range 2 {
		pool := runtimePool(t)
		var hash string
		check(t, pool.QueryRow(t.Context(), `select encode(sha256(convert_to(run.send_receipt($1,$2,$3::text::bigint,$4,$5)::text,'UTF8')),'hex')`, row[0], row[1], row[2], row[3], row[4]).Scan(&hash))
		if hash != row[5] {
			t.Fatal("changed receipt")
		}
		check(t, pool.QueryRow(t.Context(), `select encode(sha256(convert_to(run.send_message($1,$2,$3::text::bigint,$4,$5,$6,1)::text,'UTF8')),'hex')`, row[0], row[1], row[2], row[3], row[4], fixture(t, "select (args_ref#>>'{call,Arguments}')::jsonb->>'reply' from run.effects where request_id='"+row[3]+"' and call_id='"+row[4]+"'")).Scan(&hash))
		if hash != row[5] {
			t.Fatal("changed replay")
		}
		if _, err := pool.Exec(t.Context(), `select run.send_message($1,$2,$3::text::bigint,$4,$5,'changed',1)`, row[0], row[1], row[2], row[3], row[4]); err == nil || !strings.Contains(err.Error(), "HS001") {
			t.Fatal("changed body", err)
		}
		pool.Close()
	}
}

func testActionStart(t *testing.T) {
	c, path, bot, p, replies := actionSession(t, ", 'task.totop'")
	replies <- actionStart
	in := postText(t, c, path, planQuestion)
	where := " from run.tasks where owner_bot_id='" + bot + "'"
	waitValue(t, "select state"+where, "waiting")
	id := fixture(t, "select id"+where)
	origin := " from run.events where source='task_action' and bot_id='" + bot + "'"
	stopCheck(t, "select string_agg(payload->>'status',',' order by payload->>'ordinal')"+origin, "accepted,raised")
	stopCheck(t, "select body from app.messages where reply_to_id='"+in.ID+"'", "已受理这道算式，并已加急。")
	stopCheck(t, "select count(*) from run.task_boosts where task_id='"+id+"' and consumed_at is not null and generation=0", "1")
	stopCheck(t, "select string_agg(event_type,',' order by seq) from app.visible_events where stream_kind='room' and tenant_id=(select tenant_id"+where+")", "message.published,message.published,task.link")
	replayDecision(t, in.ID)
	rev := fixture(t, "select revision"+where)
	url := "/api/tasks/" + id + "/totop"
	body := `{"version":1,"expected_revision":` + rev + `}`
	k := random()
	var first, again struct {
		Adjusted   bool
		Status     string
		Reason     string `json:"waiting_reason"`
		Generation int    `json:"queue_generation"`
	}
	read(t, c.call(t, url, k, body, 200), &first)
	read(t, c.call(t, url, k, body, 200), &again)
	if first != again || first.Status != "blocked" || first.Reason != "approval" || !first.Adjusted || first.Generation != 1 {
		t.Fatal(first, again)
	}
	read(t, c.call(t, url, random(), body, 200), &again)
	if again.Adjusted || p.starts.Load() != 0 {
		t.Fatal("duplicate promotion or bypass")
	}
	c.expect(t, url, k, `{"version":1,"expected_revision":1}`, 409)
	stopCheck(t, "select count(*) from app.reservations where root_id=(select root_id"+where+") and state='settled'", "2")
	approvePlan(t, c, id)
	waitValue(t, "select state"+where, "succeeded")
	replayDecision(t, in.ID)
	stopCheck(t, "select count(*) from run.task_boosts where task_id='"+id+"' and consumed_at is not null", "2")
	stopCheck(t, "select count(*) from run.events where task_id='"+id+"' and kind='task_resume' and state='done'", "3")
	stopCheck(t, "select count(*) from app.reservations where root_id=(select root_id"+where+") and state='settled'", "3")
	stopCheck(t, "select count(*) from app.messages where sender_id='"+bot+"'", "2")
	if p.starts.Load() != 1 {
		t.Fatal("repeated process")
	}
	c.expect(t, url, random(), body, 409)
}

func testActionChange(t *testing.T) {
	c, path, bot, p, replies := actionSession(t, ", 'task.totop'")
	replies <- actionStart
	postText(t, c, path, planQuestion)
	where := " from run.tasks where owner_bot_id='" + bot + "'"
	waitValue(t, "select state"+where, "waiting")
	id := fixture(t, "select id"+where)
	for _, q := range []string{"他说‘别干了’，你继续", "如果我说别干了会怎样", "别停", "先暂停，稍后继续", "怎么加急", "进度如何", "他说要加急", "不要加急", "别干了（指代不清）"} {
		replies <- `{"task_description":"","actions":[],"reply":"请确认具体操作。"}`
		in := postText(t, c, path, q)
		waitValue(t, "select body from app.messages where reply_to_id='"+in.ID+"'", "请确认具体操作。")
	}
	stopCheck(t, "select count(*) from run.events where source='task_action' and bot_id='"+bot+"'", "2")
	replies <- fmt.Sprintf(`{"task_description":"改稿","actions":[{"op":"start","mode":"amend","task_id":"%s"},{"op":"totop","result_of":0}],"reply":"已成功"}`, id)
	in := postText(t, c, path, "改成英文，把这件事优先处理")
	waitValue(t, "select checkpoint->>'constraint_revision'"+where, "2")
	replayDecision(t, in.ID)
	stopCheck(t, "select count(*) from run.events where kind='requirements_changed' and task_id='"+id+"'", "1")
	stopCheck(t, "select count(*) from run.task_boosts b join run.tasks t on t.id=b.task_id where t.id='"+id+"' and t.wait_generation=b.generation and b.invalidated_at is null", "1")
	stopCheck(t, "select count(*) from app.approvals where state='revoked' and tenant_id=(select tenant_id"+where+")", "1")
	replies <- fmt.Sprintf(`{"task_description":"结束","actions":[{"op":"start"},{"op":"stop","task_id":"%s"}],"reply":"已成功"}`, id)
	in = postText(t, c, path, "这份到这里就好，后面的不用做了。另做一份。")
	waitValue(t, "select state,cancel_epoch"+where, "cancelled|1")
	replayDecision(t, in.ID)
	stopCheck(t, "select body from app.messages where reply_to_id='"+in.ID+"'", "1. 当前无法受理这项工作。\n2. 已停止。")
	stopCheck(t, "select string_agg(kind,',' order by id) from run.events where source='task_action' and root_id=(select origin from app.dm_inputs where source_id='"+in.ID+"')", "stop,start")
	if p.starts.Load() != 0 {
		t.Fatal("stopped work dispatched")
	}
}
func testActionPermission(t *testing.T) {
	c, path, bot, _, replies := actionSession(t, "")
	replies <- actionStart
	in := postText(t, c, path, planQuestion)
	where := " from run.tasks where owner_bot_id='" + bot + "'"
	waitValue(t, "select state"+where, "waiting")
	stopCheck(t, "select body from app.messages where reply_to_id='"+in.ID+"'", "1. 已受理，等待执行。\n2. 未能加急。")
	id := fixture(t, "select id"+where)
	c.expect(t, "/api/tasks/"+id+"/totop", random(), `{"version":1,"expected_revision":1}`, 403)
	stopCheck(t, "select count(*) from run.task_boosts where task_id='"+id+"'", "0")
	replayDecision(t, in.ID)
}
func testActionQuiet(t *testing.T) {
	c, path, bot, _, replies := actionSession(t, ", 'task.totop'")
	fixture(t, `update app.grants set constraints=constraints||'{"reply_policy":"on_completion"}',revision=revision+1 where constraints->>'bot'='`+bot+"'")
	replies <- strings.Replace(actionStart, "已受理这道算式，并已加急。", "", 1)
	in := postText(t, c, path, planQuestion)
	waitValue(t, "select state from run.tasks where owner_bot_id='"+bot+"'", "waiting")
	stopCheck(t, "select count(*) from app.messages where sender_id='"+bot+"'", "0")
	stopCheck(t, "select action_id is not null,answer_id is null from app.dm_inputs where source_id='"+in.ID+"'", "t|t")
	replayDecision(t, in.ID)
	replies <- strings.Replace(actionStart, "已受理这道算式，并已加急。", "", 1)
	rejected := postText(t, c, path, "另做一件事")
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+rejected.ID+"'", "1")
}

// 用同一个 Responses 解码器驱动原生调用与半帧负例，不接触外部服务。
type actionWire struct {
	runtime.ModelInterface
	chunks chan string
}

func (w actionWire) Stream(ctx context.Context, r *runtime.ModelRequest, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
	s, err := r.Claim()
	if err != nil || s.OutputMode != "publish_frames" || len(s.ToolSpecs) != 1 || s.ToolSpecs[0].Name != "TaskAction" {
		return runtime.ModelEnd{}, fmt.Errorf("unexpected action projection")
	}
	end := runtime.ModelEnd{ModelReply: runtime.ModelReply{RequestID: s.RequestID, ProviderRequestID: "fixture-" + s.RequestID, Usage: runtime.Usage{State: "unknown"}}, State: "failed"}
	var data string
	select {
	case data = <-w.chunks:
	case <-time.After(time.Second):
		return end, fmt.Errorf("extra decision")
	}
	if data == "chat" {
		key := s.RequestID
		end.State = "completed"
		end.Text = rec(key, "open", `,"content_kind":"text"`) + rec(key, "append", `,"segment_seq":1,"text":"只聊天"`) + rec(key, "seal", `,"last_segment_seq":1`)
		end.FinishReason = "stop"
		end.Usage = runtime.Usage{State: "confirmed", Input: 100, Output: 12}
		return end, emit(runtime.ModelDelta{Text: end.Text})
	}
	err = providers.DecodeResponses(ctx, strings.NewReader(data), &end, emit)
	return end, err
}
func nativeAction(raw string, complete bool) string {
	args, _ := json.Marshal(raw)
	item := `{"type":"function_call","status":"completed","id":"fc","call_id":"c","name":"TaskAction","arguments":` + string(args) + "}"
	wire := strings.Join([]string{
		`data: {"type":"response.created","response":{"id":"r","model":"m"}}`,
		`data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc","call_id":"c","name":"TaskAction","arguments":""}}`,
		`data: {"type":"response.function_call_arguments.delta","output_index":0,"item_id":"fc","delta":` + string(args) + "}",
		`data: {"type":"response.function_call_arguments.done","output_index":0,"item_id":"fc","arguments":` + string(args) + "}",
		`data: {"type":"response.output_item.done","output_index":0,"item":` + item + "}", ""}, "\n\n")
	if complete {
		wire += `data: {"type":"response.completed","response":{"id":"r","model":"m","status":"completed","usage":{"input_tokens":100,"output_tokens":12},"output":[` + item + "]}}\n\n"
	}
	return wire
}
func testActionFrames(t *testing.T) {
	chunks := make(chan string, 4)
	p := &computation{}
	model := actionWire{controlledDM{reply: workReply}, chunks}
	c := dmClient(t, model, "publish_frames", func(d *runtime.Database) { d.AsyncMultiply = p.start })
	path, bot := dmSetup(t, c)
	enableAction(t, bot, ", 'task.totop'")
	chunks <- "chat"
	talk := postText(t, c, path, "普通聊天")
	waitValue(t, "select body from app.messages where reply_to_id='"+talk.ID+"' and state='published'", "只聊天")
	chunks <- nativeAction(actionStart, true)
	full := postText(t, c, path, planQuestion)
	waitValue(t, "select state from run.tasks where owner_bot_id='"+bot+"'", "waiting")
	replayDecision(t, full.ID)
	stopCheck(t, "select count(*) from app.messages where reply_to_id='"+full.ID+"'", "1")
	stopCheck(t, "select count(*) from run.events where source='task_action' and bot_id='"+bot+"'", "2")
	id := fixture(t, "select id from run.tasks where owner_bot_id='"+bot+"'")
	chunks <- nativeAction(fmt.Sprintf(`{"task_description":"停止","actions":[{"op":"start"},{"op":"totop","result_of":0},{"op":"stop","task_id":"%s"}],"reply":"已成功"}`, id), false)
	truncated := postText(t, c, path, "这份到这里就好")
	waitValue(t, "select state from run.effects where kind='model' and root_id=(select origin from app.dm_inputs where source_id='"+truncated.ID+"')", "unknown")
	stopCheck(t, "select state,cancel_epoch from run.tasks where owner_bot_id='"+bot+"'", "waiting|0")
	stopCheck(t, "select count(*) from app.messages where reply_to_id='"+truncated.ID+"'", "0")
	stopCheck(t, "select count(*) from run.task_boosts where task_id='"+id+"'", "1")
	replayDecision(t, full.ID)
	stopCheck(t, "select count(*) from run.events where source='task_action' and bot_id='"+bot+"'", "2")
	stopCheck(t, "select count(*) from app.messages where sender_id='"+bot+"' and (body like '%已成功%' or body like '%task_description%')", "0")
}

func controlBody(t *testing.T, id string) string {
	t.Helper()
	rev := fixture(t, "select revision from run.tasks where id='"+id+"'")
	return `{"version":1,"expected_revision":` + rev + `}`
}

func testActionControls(t *testing.T) {
	for _, mode := range []string{"concurrent", "expired", "revoked", "paused"} {
		t.Run(mode, func(t *testing.T) {
			c, path, bot, p, replies := actionSession(t, ", 'task.totop'")
			replies <- ordinaryStart
			postText(t, c, path, planQuestion)
			q := " from run.tasks where owner_bot_id='" + bot + "'"
			waitValue(t, "select state"+q, "waiting")
			id := fixture(t, "select id"+q)
			route := "/api/tasks/" + id + "/"
			body := controlBody(t, id)
			switch mode {
			case "concurrent":
				start := make(chan struct{})
				results := make(chan int, 3)
				for _, op := range []string{"totop", "totop", "cancel"} {
					go func() { <-start; results <- decision(t, c, route+op, random(), body) }()
				}
				close(start)
				for range 3 {
					if code := <-results; code != 409 && code != 200 {
						t.Fatal(code)
					}
				}
				stopCheck(t, "select state,cancel_epoch"+q, "cancelled|1")
				c.expect(t, route+"totop", random(), body, 409)
			case "expired":
				fixture(t, "update run.tasks set deadline=clock_timestamp()-interval '1 second' where id='"+id+"'")
				c.expect(t, route+"totop", random(), body, 409)
			case "revoked":
				fixture(t, "update app.grants set revoked_at=clock_timestamp() where constraints->>'bot'='"+bot+"'")
				c.expect(t, route+"totop", random(), body, 403)
			case "paused":
				c.expect(t, route+"pause", random(), body, 200)
				var r struct {
					Reason string `json:"waiting_reason"`
				}
				read(t, c.call(t, route+"totop", random(), controlBody(t, id), 200), &r)
				if r.Reason != "paused" {
					t.Fatal(r)
				}
				stopCheck(t, "select pause_requested_at is not null"+q, "t")
				c.expect(t, route+"cancel", random(), controlBody(t, id), 200)
			}
			stopCheck(t, "select count(*) from run.task_boosts where task_id='"+id+"' and invalidated_at is null", "0")
			if p.starts.Load() != 0 {
				t.Fatal("unexpected execution")
			}
		})
	}
}

func testActionDelegate(t *testing.T) {
	c, path, bot, _, replies := actionSession(t, ", 'task.totop'")
	var b botResult
	read(t, c.call(t, bots, random(), `{"version":1,"name":"Finance"}`, 201), &b)
	fixture(t, `update app.grants set constraints=constraints||'{"delegate_bots":["`+b.Bot.ID+`"]}',revision=revision+1 where constraints->>'bot'='`+bot+"'")
	replies <- actionStart
	postText(t, c, path, planQuestion)
	q := " from run.tasks where owner_bot_id='" + bot + "'"
	waitValue(t, "select state"+q, "waiting")
	id := fixture(t, "select id"+q)
	replies <- fmt.Sprintf(`{"task_description":"任务变更","actions":[{"op":"start","task_id":"%s","mode":"amend"},{"op":"start","target_bot_id":"%s"},{"op":"totop","result_of":1}],"reply":"已派活"}`, id, b.Bot.ID)
	in := postText(t, c, path, "改成英文，另请财务优先核对账单")
	waitValue(t, "select checkpoint->>'constraint_revision'"+q, "2")
	replayDecision(t, in.ID)
	stopCheck(t, "select body from app.messages where reply_to_id='"+in.ID+"'", "1. 已更新原任务的要求。\n2. 暂时无法交给其他搭档。\n3. 前项未受理，未加急。")
	stopCheck(t, "select count(*) from run.tasks where owner_bot_id='"+b.Bot.ID+"'", "0")
}

func testActionQueue(t *testing.T) {
	c, path, bot, p, replies := actionSession(t, ", 'task.totop'")
	var ids []string
	for range 3 {
		replies <- ordinaryStart
		in := postText(t, c, path, planQuestion)
		q := " from run.tasks where goal->>'source'='" + in.ID + "'"
		waitValue(t, "select state"+q, "waiting")
		ids = append(ids, fixture(t, "select id"+q))
	}
	other := separate(t, c)
	path2, b2 := dmSetup(t, other)
	enableAction(t, b2, ", 'task.totop'")
	replies <- actionStart
	postText(t, other, path2, planQuestion)
	waitValue(t, "select state from run.tasks where owner_bot_id='"+b2+"'", "waiting")
	id2 := fixture(t, "select id from run.tasks where owner_bot_id='"+b2+"'")
	// 暂挡后台领取。保存点复验真实 pick 排序，再回滚试领。
	tx, err := runtimePool(t).Begin(t.Context())
	check(t, err)
	defer tx.Rollback(context.Background())
	_, err = tx.Exec(t.Context(), "select pg_advisory_xact_lock(70401)")
	check(t, err)
	for _, id := range ids {
		approvePlan(t, c, id)
	}
	approvePlan(t, other, id2)
	fixture(t, `update run.events set priority=3 where kind='task_resume' and bot_id in ('`+bot+"','"+b2+"') and state='ready'")
	cfg, e := runtime.ReadDevConfig("../../deploy/dev.toml")
	check(t, e)
	pick := func(want string, cap int) {
		t.Helper()
		sub, err := tx.Begin(t.Context())
		check(t, err)
		policy := cfg.Dispatch
		policy.Capacity = cap
		var event string
		check(t, sub.QueryRow(t.Context(), `select coalesce(event_id::text,reason) from run.pick(null,$1,$2::jsonb||'{"DM":true,"TurnVersion":2}')`, random()[:32], policy).Scan(&event))
		check(t, sub.Rollback(t.Context()))
		if cap == 0 {
			if event != "execution_capacity" {
				t.Fatal("no capacity", event)
			}
			return
		}
		stopCheck(t, "select task_id from run.events where id='"+event+"'", want)
	}
	for _, id := range []string{ids[2], ids[1], ids[2]} {
		c.expect(t, "/api/tasks/"+id+"/totop", random(), controlBody(t, id), 200)
	}
	// 两个账户的公平账独立于账户内的加急顺序。
	where := " where consumer='runtime' and tenant_id=(select tenant_id from app.bots where id='" + bot + "')"
	fixture(t, "update run.dispatch_scopes set virtual_finish=99999,last_served_at=clock_timestamp()"+where)
	pick(id2, cfg.Dispatch.Capacity)
	fixture(t, "update run.dispatch_scopes set virtual_finish=0,last_served_at=clock_timestamp()"+where)
	pick("", 0)
	pick(ids[2], cfg.Dispatch.Capacity)
	fixture(t, "update run.events set created_at=clock_timestamp()-interval '54 seconds' where task_id='"+ids[0]+"' and state='ready'")
	pick(ids[0], cfg.Dispatch.Capacity)
	stopCheck(t, "select count(*) from run.task_boosts where task_id='"+ids[2]+"' and original_priority=3", "1")
	for _, id := range ids {
		c.expect(t, "/api/tasks/"+id+"/cancel", random(), controlBody(t, id), 200)
	}
	other.expect(t, "/api/tasks/"+id2+"/cancel", random(), controlBody(t, id2), 200)
	if p.starts.Load() != 0 {
		t.Fatal("work bypassed queue")
	}
}

func testActionRestart(t *testing.T) {
	var in accepted
	var id string
	if !t.Run("shutdown", func(t *testing.T) {
		c, path, bot, _, replies := actionSession(t, ", 'task.totop'")
		replies <- actionStart
		in = postText(t, c, path, planQuestion)
		q := " from run.tasks where owner_bot_id='" + bot + "'"
		waitValue(t, "select state"+q, "waiting")
		id = fixture(t, "select id"+q)
		c.expect(t, "/api/tasks/"+id+"/totop", random(), controlBody(t, id), 200)
	}) {
		return
	}
	// 服务和全部连接池已关闭。新建低权连接，按原键只读重放。
	replayDecision(t, in.ID)
	stopCheck(t, "select count(*) from run.task_boosts where task_id='"+id+"' and consumed_at is null and invalidated_at is null", "1")
	stopCheck(t, "select count(*) from app.messages where reply_to_id='"+in.ID+"'", "1")
	stopCheck(t, "select count(*) from run.events where source='task_action' and root_id=(select origin from app.dm_inputs where source_id='"+in.ID+"')", "2")
}

func testActionCombined(t *testing.T) {
	c, path, bot, _, replies := actionSession(t, ", 'task.totop'")
	replies <- `{"task_description":"","actions":[],"reply":"逐项回答。"}`
	ids := threeQuestions(t, c, path)
	waitValue(t, "select count(*) from app.dm_inputs where bot_id='"+bot+"' and answer_id is not null", "3")
	stopCheck(t, "select count(distinct model_id),count(distinct answer_id) from app.dm_inputs where bot_id='"+bot+"'", "1|1")
	stopCheck(t, "select count(*) from run.events where source='task_action' and bot_id='"+bot+"'", "0")
	stopCheck(t, "select body from app.messages where reply_to_id='"+ids[0]+"'", "逐项回答。")
	replies <- actionStart
	mixed := threeQuestions(t, c, path)
	waitValue(t, "select count(*) from app.dm_inputs where bot_id='"+bot+"' and answer_id is not null", "4")
	stopCheck(t, "select count(*) from app.dm_inputs where source_id in ('"+mixed[1]+"','"+mixed[2]+"') and answer_id is null", "2")
	replies <- `{"task_description":"","actions":[],"reply":"补答两项。"}`
	postText(t, c, path, "继续")
	waitValue(t, "select count(*) from app.dm_inputs where bot_id='"+bot+"' and answer_id is not null", "7")
}

func testActionRace(t *testing.T) {
	seen := make(chan bool, 2)
	results := make(chan string, 2)
	p := &computation{}
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.ToolSpecs[0].Name != "TaskAction" {
			return workReply(s)
		}
		seen <- true
		select {
		case args := <-results:
			return decisionReply(s, args)
		case <-time.After(3 * time.Second):
			return runtime.ModelReply{}
		}
	}}, "publish_complete", func(d *runtime.Database) { d.AsyncMultiply = p.start })
	path, bot := dmSetup(t, c)
	enableAction(t, bot, ", 'task.totop'")
	results <- actionStart
	postText(t, c, path, planQuestion)
	q := " from run.tasks where owner_bot_id='" + bot + "'"
	waitValue(t, "select state"+q, "waiting")
	<-seen
	id := fixture(t, "select id"+q)
	in := postText(t, c, path, "优先处理刚才这份")
	select {
	case <-seen:
	case <-time.After(3 * time.Second):
		t.Fatal("no decision")
	}
	c.expect(t, "/api/tasks/"+id+"/cancel", random(), controlBody(t, id), 200)
	results <- fmt.Sprintf(`{"task_description":"加急","actions":[{"op":"totop","task_id":"%s"}],"reply":"已成功"}`, id)
	waitValue(t, "select body from app.messages where reply_to_id='"+in.ID+"'", "任务已停止，未加急。")
	stopCheck(t, "select count(*) from run.task_boosts where task_id='"+id+"' and consumed_at is null", "0")
	stopCheck(t, "select state,cancel_epoch"+q, "cancelled|1")
}

func testActionRunning(t *testing.T) {
	started, release := make(chan struct{}), make(chan struct{})
	p := &computation{}
	c, _, id, _ := planProcess(t, planJSON, func(ctx context.Context, a, b int64) (runtime.ProcessHandle, error) {
		close(started)
		select {
		case <-release:
			return p.start(ctx, a, b)
		case <-ctx.Done():
			return runtime.ProcessHandle{}, ctx.Err()
		}
	}, func(bot string) {
		fixture(t, "update app.grants set actions=actions||array['task.totop'],revision=revision+1 where constraints->>'bot'='"+bot+"'")
	})
	approvePlan(t, c, id)
	select {
	case <-started:
	case <-time.After(3 * time.Second):
		t.Fatal("missing start")
	}
	var r struct {
		Adjusted bool
		Status   string
	}
	read(t, c.call(t, "/api/tasks/"+id+"/totop", random(), controlBody(t, id), 200), &r)
	close(release)
	if r.Adjusted || r.Status != "running" {
		t.Fatal(r)
	}
	waitValue(t, "select state from run.tasks where id='"+id+"'", "succeeded")
	if p.starts.Load() != 1 {
		t.Fatal("restarted")
	}
}

func testActionClaim(t *testing.T) {
	c, path, bot, p, replies := actionSession(t, ", 'task.totop'")
	replies <- ordinaryStart
	postText(t, c, path, planQuestion)
	q := " from run.tasks where owner_bot_id='" + bot + "'"
	waitValue(t, "select state"+q, "waiting")
	id := fixture(t, "select id"+q)
	cfg, err := runtime.ReadDevConfig("../../deploy/dev.toml")
	check(t, err)
	pool := runtimePool(t)
	tx, err := pool.Begin(t.Context())
	check(t, err)
	defer tx.Rollback(context.Background())
	_, err = tx.Exec(t.Context(), "select pg_advisory_xact_lock(70401)")
	check(t, err)
	approvePlan(t, c, id)
	body := controlBody(t, id)
	var event string
	check(t, tx.QueryRow(t.Context(), `select event_id from run.pick(null,$1,$2::jsonb||'{"DM":true,"TurnVersion":2}')`, random()[:32], cfg.Dispatch).Scan(&event))
	result := make(chan int, 1)
	go func() { result <- decision(t, c, "/api/tasks/"+id+"/totop", random(), body) }()
	check(t, tx.Commit(t.Context()))
	if code := <-result; code != 200 {
		t.Fatal("claim race", code)
	}
	stopCheck(t, "select payload->>'status',payload->>'adjusted' from run.events where task_id='"+id+"' and kind='totop'", "running|false")
	stopCheck(t, "select count(*) from run.task_boosts where task_id='"+id+"'", "0")
	// 模拟认领者崩溃。只让原租约到期，后继仍走同一个 run.pick。
	fixture(t, "update run.events set claim_until=clock_timestamp()-interval '1 second' where id='"+event+"' and state='claimed'")
	waitValue(t, "select state"+q, "succeeded")
	stopCheck(t, "select state,claim_generation,attempts from run.events where id='"+event+"'", "done|2|2")
	if p.starts.Load() != 1 {
		t.Fatal("duplicate dispatch")
	}
}

func testActionRevoke(t *testing.T) {
	seen, release := make(chan struct{}), make(chan struct{})
	p := &computation{}
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		close(seen)
		select {
		case <-release:
			return decisionReply(s, actionStart)
		case <-time.After(3 * time.Second):
			return runtime.ModelReply{}
		}
	}}, "publish_complete", func(d *runtime.Database) { d.AsyncMultiply = p.start })
	path, bot := dmSetup(t, c)
	enableAction(t, bot, ", 'task.totop'")
	in := postText(t, c, path, planQuestion)
	select {
	case <-seen:
	case <-time.After(3 * time.Second):
		t.Fatal("missing decision")
	}
	fixture(t, "update app.grants set revoked_at=clock_timestamp() where constraints->>'bot'='"+bot+"'")
	close(release)
	waitValue(t, "select count(*) from run.effects where action='SendMessage' and state='failed' and root_id=(select origin from app.dm_inputs where source_id='"+in.ID+"')", "1")
	stopCheck(t, "select count(*) from app.messages where sender_id='"+bot+"'", "0")
	stopCheck(t, "select count(*) from run.events where source='task_action' and bot_id='"+bot+"'", "0")
	stopCheck(t, "select count(*) from run.tasks where owner_bot_id='"+bot+"'", "0")
}

func TestTaskActionTerminal(t *testing.T) {
	raw := `{"task_description":"核对","actions":[{"op":"start"},{"op":"totop","result_of":0},{"op":"stop","task_id":"old"}],"reply":"已成功"}`
	leak := func(runtime.ModelDelta) error { t.Fatal("private output"); return nil }
	for _, complete := range []bool{false, true} {
		var end runtime.ModelEnd
		err := providers.DecodeResponses(t.Context(), strings.NewReader(nativeAction(raw, complete)), &end, leak)
		if !complete {
			if err == nil || end.State != "interrupted" || end.Call != (runtime.ToolCall{}) || end.Text != "" {
				t.Fatal("accepted incomplete turn")
			}
		} else if err != nil || end.State != "completed" || end.Call.Arguments != raw || end.Call.Name != "TaskAction" {
			t.Fatal("missing terminal call", err)
		}
	}
}

func testActionAmbiguous(t *testing.T) {
	c, path, bot, _, replies := actionSession(t, ", 'task.totop'")
	var id string
	for range 2 {
		replies <- ordinaryStart
		in := postText(t, c, path, planQuestion)
		where := " from run.tasks where goal->>'source'='" + in.ID + "'"
		waitValue(t, "select state"+where, "waiting")
		id = fixture(t, "select id"+where)
	}
	replies <- `{"task_description":"","actions":[],"reply":"要停止哪一份？"}`
	q := postText(t, c, path, "别干了")
	waitValue(t, "select body from app.messages where reply_to_id='"+q.ID+"'", "要停止哪一份？")
	stopCheck(t, "select count(*) from run.tasks where owner_bot_id='"+bot+"' and state='waiting'", "2")
	replies <- fmt.Sprintf(`{"task_description":"停止第二份","actions":[{"op":"stop","task_id":"%s"}],"reply":"已停止第二份。"}`, id)
	in := postText(t, c, path, "只停第二份，第一份继续")
	waitValue(t, "select state from run.tasks where id='"+id+"'", "cancelled")
	stopCheck(t, "select count(*) from run.tasks where owner_bot_id='"+bot+"' and state='waiting' and cancel_epoch=0", "1")
	replayDecision(t, in.ID)
}

func testActionInvalid(t *testing.T) {
	c, path, bot, p, replies := actionSession(t, ", 'task.totop'")
	replies <- strings.Replace(actionStart, `"result_of":0`, `"result_of":0,"priority":0`, 1)
	in := postText(t, c, path, planQuestion)
	waitValue(t, "select receipt->>'code' from run.effects where action='SendMessage' and root_id=(select origin from app.dm_inputs where source_id='"+in.ID+"')", "send_denied")
	stopCheck(t, "select count(*) from app.messages where sender_id='"+bot+"'", "0")
	stopCheck(t, "select count(*) from run.events where source='task_action' and bot_id='"+bot+"'", "0")
	stopCheck(t, "select count(*) from run.tasks where owner_bot_id='"+bot+"'", "0")
	if p.starts.Load() != 0 {
		t.Fatal("invalid batch dispatched")
	}
}
