package live

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

// 先验证已经接通的首位工作者和共用控制。未把首位执行当成祖孙或巡检实测。
func TestT1102(t *testing.T) {
	t.Run("cancel_before_replacement", testCancelQueuedChild)
	t.Run("steer", testActiveSteer)
	t.Run("tree", func(t *testing.T) { testChildTree(t, false, false) })
	t.Run("replace", func(t *testing.T) { testChildTree(t, true, false) })
	t.Run("contest", func(t *testing.T) { testChildTree(t, true, true) })
	for _, kind := range []string{"normal", "progress", "wrong"} {
		t.Run("inspect_"+kind, func(t *testing.T) { testInspectChild(t, kind) })
	}
	t.Run("model_stop_late", testChildStop)
	t.Run("inspect_stop", func(t *testing.T) { testInspectChild(t, "stop") })
}

func testCancelQueuedChild(t *testing.T) {
	entered := make(chan runtime.ModelSpec, 3)
	release := make(chan struct{})
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.Purpose == "work" {
			entered <- s
			select {
			case <-release:
			case <-time.After(10 * time.Second):
			}
			return runtime.ModelReply{FinishReason: "stop", Text: originalResult}
		}
		return decisionReply(s, `{"task_description":"校对","actions":[{"op":"start"}],"reply":"已接单。"}`)
	}}, "publish_complete")
	path, bot := dmSetup(t, c)
	grantWorker(t, bot, 1)
	// 占满本 Bot，第二项撤销后只准第三项递补。每项走原来的真实受理事务。
	submit := func() accepted {
		t.Helper()
		in := postText(t, c, path, workerGoal)
		waitValue(t, "select body from app.messages where reply_to_id='"+in.ID+"'", "已接单。")
		return in
	}
	claimed := func(in accepted) runtime.ModelSpec {
		t.Helper()
		select {
		case s := <-entered:
			if len(s.InputIDs) != 1 || s.InputIDs[0] != in.ID {
				t.Fatal("错误递补", s.RunID)
			}
			return s
		case <-time.After(4 * time.Second):
			t.Fatal("未认领")
		}
		return runtime.ModelSpec{}
	}
	first := submit()
	a := claimed(first)
	second := submit()
	third := submit()
	q := " from run.tasks where owner_bot_id='" + bot + "' and goal->>'source'='" + second.ID + "'"
	stopCheck(t, "select state"+q, "ready")
	id := fixture(t, "select id"+q)
	route := "/api/tasks/" + id + "/cancel"
	key, body := random(), controlBody(t, id)
	for range 2 {
		c.expect(t, route, key, body, 200)
	}
	stopCheck(t, "select state,cancel_epoch"+q, "cancelled|1")
	stopCheck(t, "select count(*) from run.events where task_id='"+id+"' and state in ('ready','parked','claimed')", "0")
	stopCheck(t, "select count(*) from run.runs where id='"+a.RunID+"' and state='active'", "1")
	close(release)
	b := claimed(third)
	if a.RootID == b.RootID {
		t.Fatal("独立交办混根")
	}
	for _, in := range []accepted{first, third} {
		waitValue(t, "select count(*) from app.messages where reply_to_id='"+in.ID+"' and body='"+originalResult+"'", "1")
	}
	stopCheck(t, "select children_started from run.root_scopes where id=(select root_id"+q+")", "0")
	stopCheck(t, "select count(*) from run.tasks where owner_bot_id='"+bot+"' and kind='child' and first_run_id is not null", "2")
	stopCheck(t, "select count(*) from run.events where bot_id='"+bot+"' and source='child_done' and state='done'", "2")
	stopCheck(t, "select count(*) from app.messages where reply_to_id='"+second.ID+"'", "1")
	t.Log("已撤排队项", id, "首启", a.RunID, "递补", b.RunID)
}

func testActiveSteer(t *testing.T) {
	first := make(chan runtime.ModelSpec, 2)
	release := make(chan struct{})
	ids := make(chan string, 1)
	const amendment = "改成三行，取消旧稿。"
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		body := s.Messages[len(s.Messages)-1].Content
		if s.Purpose == "work" {
			first <- s
			if strings.Contains(body, amendment) {
				if !strings.Contains(body, workerGoal) {
					t.Error("丢失最初约束")
				}
				return runtime.ModelReply{FinishReason: "stop", Text: "新\n三\n行"}
			}
			select {
			case <-release:
			case <-time.After(8 * time.Second):
			}
			return runtime.ModelReply{FinishReason: "stop", Text: "不许发旧稿"}
		}
		if strings.Contains(body, amendment) {
			return decisionReply(s, fmt.Sprintf(`{"task_description":"改稿","actions":[{"op":"start","mode":"amend","task_id":"%s"}],"reply":"已调整。"}`, <-ids))
		}
		return decisionReply(s, `{"task_description":"校对","actions":[{"op":"start"}],"reply":"已受理。"}`)
	}}, "publish_complete")
	path, bot := dmSetup(t, c)
	grantWorker(t, bot, 1)
	src := postText(t, c, path, workerGoal)
	q := " from run.tasks where owner_bot_id='" + bot + "'"
	var a runtime.ModelSpec
	select {
	case a = <-first:
	case <-time.After(4 * time.Second):
		t.Fatal("未认领")
	}
	ids <- fixture(t, "select id"+q+" and kind='work'")
	postText(t, c, path, amendment)
	waitValue(t, "select count(*)"+q+" and checkpoint->>'constraint_revision'='2'", "2")
	close(release)
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and body='新\n三\n行'", "1")
	stopCheck(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and body='不许发旧稿'", "0")
	stopCheck(t, "select count(*) from run.events where root_id='"+a.RootID+"' and source='SteerChild' and state='done' and not payload ?| array['text','body','messages']", "1")
	stopCheck(t, "select children_started from run.root_scopes where id='"+a.RootID+"'", "1")
	if len(first) != 1 || (<-first).RunID != a.RunID {
		t.Fatal("改稿换人或重跑")
	}
}

func inspectionSlots(t *testing.T) func(*runtime.Database) {
	config, err := os.ReadFile("../../deploy/dev.toml")
	check(t, err)
	path := t.TempDir() + "/inspect.toml"
	check(t, os.WriteFile(path, []byte(strings.Replace(string(config), "model_slots = 2", "model_slots = 5", 1)), 0600))
	cfg, err := runtime.ReadDevConfig(path)
	check(t, err)
	return func(d *runtime.Database) { *d = *cfg.Database }
}

// 三路并发停止会保留在途待核额度，独立专库执行。
func TestChildStopRace(t *testing.T) { testInspectChild(t, "race") }

func testInspectChild(t *testing.T, kind string) {
	stopReady := make(chan struct{}, 1)
	rootTask := make(chan string, 1)
	work := make(chan runtime.ModelSpec, 2)
	review := make(chan runtime.ModelSpec, 2)
	release, complete := make(chan struct{}), make(chan struct{})
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		switch s.Purpose {
		case "work":
			work <- s
			select {
			case <-release:
			case <-time.After(8 * time.Second):
			}
			return runtime.ModelReply{FinishReason: "stop", Text: "校对完毕"}
		case "child.inspect":
			if len(s.ToolSpecs) != 0 || len(s.Messages) != 2 || strings.Contains(s.Messages[1].Content, workerGoal) {
				t.Error("巡检越权")
			}
			var input struct {
				Task string `json:"task_id"`
			}
			checkErr := json.Unmarshal([]byte(s.Messages[1].Content), &input)
			if checkErr != nil || input.Task == "" {
				t.Error("无目标")
			}
			review <- s
			select {
			case <-complete:
			case <-time.After(6 * time.Second):
			}
			if kind == "wrong" {
				input.Task = s.RootID
			}
			return runtime.ModelReply{FinishReason: "stop", Text: fmt.Sprintf(`{"action":"Stop","task_id":"%s"}`, input.Task)}
		}
		if kind == "race" && strings.Contains(s.Messages[len(s.Messages)-1].Content, "请马上停止校对") {
			stopReady <- struct{}{}
			select {
			case <-complete:
			case <-time.After(4 * time.Second):
				return runtime.ModelReply{}
			}
			return decisionReply(s, fmt.Sprintf(`{"task_description":"停止","actions":[{"op":"stop","task_id":"%s"}],"reply":"已停止。"}`, <-rootTask))
		}
		return decisionReply(s, `{"task_description":"校对","actions":[{"op":"start"}],"reply":"我来处理。"}`)
	}}, "publish_complete", inspectionSlots(t))
	defer func() {
		select {
		case <-release:
		default:
			close(release)
		}
	}()
	path, bot := dmSetup(t, c)
	grantWorker(t, bot, 1)
	fixture(t, `update app.grants set actions=actions||array['task.inspect','task.inspect.stop'],constraints=constraints||'{"inspection_stop":{"failure_key":"bad_receipt","minimum":2}}',revision=revision+1 where constraints->>'bot'='`+bot+"'")
	postText(t, c, path, workerGoal)
	var a runtime.ModelSpec
	select {
	case a = <-work:
	case <-time.After(4 * time.Second):
		t.Fatal("未认领")
	}
	if fixture(t, "select to_regprocedure('app.inspection_due(uuid,timestamptz)') is not null") != "t" {
		t.Fatal("缺静默计时与巡检入口")
	}
	q := " from run.runs where id='" + a.RunID + "'"
	stopCheck(t, "select app.inspection_due(id,greatest(started_at,last_child_action_at,last_child_output_at)+interval '899 seconds'),app.inspection_due(id,greatest(started_at,last_child_action_at,last_child_output_at)+interval '900 seconds')"+q, "f|t")
	tid := fixture(t, "select task_id"+q)
	if kind != "normal" {
		fixture(t, `update run.tasks set checkpoint=jsonb_set(checkpoint,'{limits}',checkpoint->'limits'||'{"failure_key":"bad_receipt","failure_streak":2}'::jsonb) where id='`+tid+"'")
	}
	fixture(t, "update run.runs set started_at=clock_timestamp()-interval '900 seconds',last_child_action_at=null,last_child_output_at=null where id='"+a.RunID+"'")
	select {
	case v := <-review:
		if v.RootID != a.RootID {
			t.Fatal("脱根")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("未巡检")
	}
	if kind == "race" {
		// 对话与按钮停止本次交办，巡检仅可停止其中受检的工作者。
		target := fixture(t, "select id from run.tasks where root_id='"+a.RootID+"' and kind='work'")
		rootTask <- target
		body := controlBody(t, target)
		src := postText(t, c, path, "请马上停止校对")
		select {
		case <-stopReady:
		case <-time.After(3 * time.Second):
			t.Fatal("主模型未进入控制")
		}
		button := make(chan int, 1)
		go func() { <-complete; button <- decision(t, c, "/api/tasks/"+target+"/cancel", random(), body) }()
		close(complete)
		code := <-button
		if code != 200 && code != 409 {
			t.Fatal("停止控件", code)
		}
		waitValue(t, "select count(*) from run.tasks where id='"+tid+"' and state='cancelled' and cancel_epoch=1", "1")
		waitValue(t, "select count(*) from run.runs where root_id='"+a.RootID+"' and state='active'", "0")
		waitValue(t, "select count(*) from run.runs where root_id=(select origin from app.dm_inputs where source_id='"+src.ID+"') and state<>'active'", "1")
		close(release)
		stopCheck(t, "select count(*) from run.effects where originating_run_id='"+a.RunID+"' and kind='model' and state='unknown'", "1")
		stopCheck(t, "select count(*) from run.tasks where root_id='"+a.RootID+"' and cancel_epoch>1", "0")
		stopCheck(t, "select count(*) from app.messages where sender_id='"+bot+"' and body='校对完毕'", "0")
		stopCheck(t, "select count(*) from run.events where source='child_inspection' and task_id='"+tid+"'", "1")
		t.Log("按钮返回", code, "受检任务", tid)
		return
	}
	if kind == "progress" {
		fixture(t, "update run.runs set last_child_output_at=clock_timestamp(),progress_epoch=progress_epoch+1 where id='"+a.RunID+"'")
	}
	close(complete)
	waitValue(t, "select count(*) from run.events where source='inspection_control' and task_id='"+tid+"'", "1")
	want := "running"
	if kind == "stop" {
		want = "cancelled"
	}
	stopCheck(t, "select state from run.tasks where id='"+tid+"'", want)
	stopCheck(t, "select count(*) from app.reservations where root_id='"+a.RootID+"' and limit_snapshot->>'purpose'='child.inspect' and state='settled'", "1")
	stopCheck(t, "select count(*) from run.events where source='child_inspection' and task_id='"+tid+"'", "1")
	close(release)
	if want == "running" {
		waitValue(t, "select state from run.tasks where id='"+tid+"'", "succeeded")
	}
	if len(review) != 0 {
		t.Fatal("重复巡检")
	}
}

func testChildTree(t *testing.T, replace, contest bool) {
	wait := make(chan bool, 2)
	total := 3
	if replace {
		total = 7
	}
	entered := make(chan int, 12)
	done := make(chan struct{})
	model := controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.Purpose != "work" {
			return decisionReply(s, `{"task_description":"校对","actions":[{"op":"start"}],"reply":"已受理。"}`)
		}
		var n int
		fmt.Sscanf(s.Messages[1].Content, `{"part":%d}`, &n)
		entered <- n
		if contest && (n == 2 || n == 3) && !strings.Contains(s.Messages[1].Content, "replaces") {
			wait <- true
			select {
			case <-done:
			case <-time.After(5 * time.Second):
				t.Error("两项未同时进入")
			}
			return runtime.ModelReply{FinishReason: "stop", Text: " "}
		}
		if !contest && replace && n == 2 && len(entered) == 2 {
			return runtime.ModelReply{FinishReason: "stop", Text: " "}
		}
		if !replace && n == 3 {
			select {
			case <-done:
			case <-time.After(8 * time.Second):
			}
		}
		return runtime.ModelReply{FinishReason: "stop", Text: fmt.Sprintf("第%d项", n)}
	}}
	c := dmClient(t, model, "publish_complete", inspectionSlots(t))
	if contest {
		var db runtime.Database
		inspectionSlots(t)(&db)
		second, err := runtime.OpenDMs(t.Context(), &db, model, false, func(string) {})
		check(t, err)
		finished := make(chan struct{})
		quit := make(chan struct{})
		defer func() { close(quit); <-finished; second.Close() }()
		go func() {
			defer close(finished)
			for {
				select {
				case <-quit:
					return
				case <-time.After(100 * time.Millisecond):
					if e := second.ProcessChild(t.Context()); e != nil && !strings.Contains(e.Error(), "empty_work") {
						t.Error(e)
						return
					}
				}
			}
		}()
	}
	defer func() {
		select {
		case <-done:
		default:
			close(done)
		}
	}()
	path, bot := dmSetup(t, c)
	slots := 1
	if contest {
		slots = 3
	}
	grantWorker(t, bot, slots)
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['task.parts'],constraints=constraints||'{"root_workers":%d,"work_tokens":20000,"work_parts":{"goal":"校对","count":%d,"nested":true,"replace_empty":%t}}',revision=revision+1 where constraints->>'bot'='%s';update run.worker_gate set slots=0`, slots, total, replace, bot))
	defer fixture(t, "update run.worker_gate set slots=256")
	src := postText(t, c, path, workerGoal)
	q := " from run.tasks where owner_bot_id='" + bot + "'"
	waitValue(t, "select count(*)"+q, fmt.Sprint(total+1))
	first := fixture(t, "select id"+q+" and checkpoint->>'part'='1'")
	child := fixture(t, "select id"+q+" and checkpoint->>'part'='2'")
	if fixture(t, "select parent_id"+q+" and id='"+child+"'") != first {
		t.Fatal("缺真实孙代")
	}
	pause := func(id string) { c.expect(t, "/api/tasks/"+id+"/pause", random(), controlBody(t, id), 200) }
	resume := func(id string) {
		rev := fixture(t, "select revision"+q+" and id='"+id+"'")
		c.expect(t, "/api/tasks/"+id+"/resume", random(), fmt.Sprintf(`{"version":1,"expected_revision":%s,"pause_revision":%s}`, rev, rev), 200)
	}
	if !replace {
		pause(child)
		pause(first)
		fixture(t, "update run.worker_gate set slots=3")
		time.Sleep(420 * time.Millisecond)
		stopCheck(t, "select count(first_run_id)"+q, "0")
		resume(first)
		waitValue(t, "select state"+q+" and id='"+first+"'", "waiting")
		stopCheck(t, "select count(*)"+q+" and pause_requested_at is not null", "1")
		stopCheck(t, "select count(first_run_id)"+q+" and id='"+child+"'", "0")
		resume(child)
		close(done)
	} else {
		fixture(t, "update run.worker_gate set slots=3")
	}
	if contest {
		for range 2 {
			select {
			case <-wait:
			case <-time.After(4 * time.Second):
				t.Fatal("没有抢占窗口")
			}
		}
		close(done)
		waitValue(t, "select state"+q+" and kind='work'", "failed")
		stopCheck(t, "select count(*)"+q+" and checkpoint ? 'replaces'", "1")
	} else {
		waitValue(t, "select count(*)"+q+" and state='succeeded'", fmt.Sprint(total+1))
	}
	n := total
	if replace {
		n++
	}
	stopCheck(t, "select count(first_run_id),count(distinct session_id)"+q, fmt.Sprintf("%d|%d", n, n+1))
	stopCheck(t, "select children_started from run.root_scopes where id=(select origin from app.dm_inputs where source_id='"+src.ID+"')", fmt.Sprint(n))
	sent := "1"
	if contest {
		sent = "0"
	}
	stopCheck(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and body like '第1项%'", sent)
	if len(entered) != n {
		t.Fatal("首启不一致")
	}
}
