package live

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

// 可见候选不等于执行授权。真实投递和通路未获前置放行时，仍需验证拒绝没有副作用。
func TestT1203(t *testing.T) {
	t.Run("letters", testPeerMail)
	t.Run("route_options", testRouteOptions)
	t.Run("candidate_only", func(t *testing.T) { testDelegateBoundary(t, false) })
	t.Run("revoked_before_receipt", func(t *testing.T) { testDelegateBoundary(t, true) })
	for _, kind := range []string{"direct", "third", "fourth", "cycle", "declined", "blocked", "forged", "self", "revoke", "stop"} {
		t.Run(kind, func(t *testing.T) { testDelegateRoute(t, kind) })
	}

}

// 两个获准搭档，同一轮主模型按当前可用分工选择。第三条未授权路线不得出现在模型输入。
func testRouteOptions(t *testing.T) {
	starts := make(chan string, 4)
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.Purpose == "work" {
			starts <- s.RunID
			return runtime.ModelReply{FinishReason: "stop", Text: "校对已完成"}
		}
		var input struct {
			Options []struct {
				ID         string `json:"bot_id"`
				Assignment string
				Available  bool
			} `json:"delegate_options"`
		}
		body := s.Messages[len(s.Messages)-1].Content
		if err := json.Unmarshal([]byte(body), &input); err != nil || len(input.Options) != 2 || strings.Contains(body, "未授权路线") {
			t.Error("缺少可选分工或暴露了额外路线")
			return decisionReply(s, `{"task_description":"","actions":[],"reply":"无法选择。"}`)
		}
		eligible := ""
		for _, opt := range input.Options {
			if opt.Available && opt.Assignment == "校对文字" {
				eligible = opt.ID
			}
			if opt.Assignment == "整理表格" && opt.Available {
				t.Error("未屏蔽无余量的路线")
			}
		}
		if eligible == "" {
			t.Error("没有可用的校对搭档")
			return runtime.ModelReply{}
		}
		return decisionReply(s, fmt.Sprintf(`{"task_description":"校对这段说明","actions":[{"op":"start","target_bot_id":"%s","delivery":"origin"}],"reply":"已交给校对搭档。"}`, eligible))
	}}, "publish_complete", inspectionSlots(t))
	path, a := dmSetup(t, c)
	b, d := c.create(t, random()).Bot, c.create(t, random()).Bot
	grantWorker(t, a, 3)
	room := strings.Split(path, "/")[3]
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['task.accept','task.delegate','task.chat_text','dm.history','task.reply_dm'],
 constraints=(constraints-'work_hash')||'{"chat_room":"%s","work_tokens":16384,"delegate_bots":["%s","%s"],"chat_bots":["%s","%s"],
 "delegate_routes":{"%s":[{"bot":"%s","version":1,"available":false,"accept":true,"assignment":"整理表格"}],
 "%s":[{"bot":"%s","version":1,"available":true,"accept":true,"assignment":"校对文字"}],
 "%s":[{"bot":"%s","version":1,"available":true,"accept":true,"assignment":"未授权路线"}]}}',
 revision=revision+1 where constraints->>'bot'='%s'`, room, b.ID, d.ID, b.ID, d.ID, b.ID, b.ID, d.ID, d.ID, a, a, a))
	msg := postText(t, c, path, "请找有空的文字搭档校对这段说明")
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+msg.ID+"' and room_id='"+room+"' and body='校对已完成'", "1")
	root := fixture(t, "select origin from app.dm_inputs where source_id='"+msg.ID+"'")
	stopCheck(t, "select count(*) from run.tasks where root_id='"+root+"' and owner_bot_id='"+b.ID+"'", "0")
	stopCheck(t, "select count(*) from run.tasks where root_id='"+root+"' and owner_bot_id='"+d.ID+"' and kind='delegated'", "1")
	stopCheck(t, "select count(*) from run.tasks where root_id='"+root+"' and owner_bot_id='"+d.ID+"' and kind='child'", "1")
	stopCheck(t, "select count(*) from run.effects where root_id='"+root+"' and kind='model'", "2")
	if len(starts) != 1 {
		t.Fatal("工作重复或缺失")
	}
	t.Log("authorized route, original room", msg.ID, root, d.ID)
}

func testDelegateBoundary(t *testing.T, revoke bool) {
	calls := make(chan runtime.ModelSpec, 4)
	answer := make(chan string, 4)
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.Purpose != "dm.reply" || len(s.ToolSpecs) != 1 || s.ToolSpecs[0].Name != "TaskAction" {
			t.Error("派活拒绝后触发了额外执行", s.Purpose)
			return runtime.ModelReply{}
		}
		calls <- s
		select {
		case raw := <-answer:
			return decisionReply(s, raw)
		case <-time.After(5 * time.Second):
			return runtime.ModelReply{}
		}
	}}, "publish_complete")
	path, a := dmSetup(t, c)
	b := c.create(t, random()).Bot.ID
	other := separate(t, c)
	other.register(t, random()[:18]+"@example.invalid", random())
	foreign := other.create(t, random()).Bot.ID
	grantWorker(t, a, 1)
	// 故意在合成候选中混入自己和外域 Bot。它们都不能进入模型可选择的列表。
	fixture(t, fmt.Sprintf(`update app.grants set constraints=constraints||'{"delegate_bots":["%s","%s","%s"]}',revision=revision+1 where constraints->>'bot'='%s'`, a, b, foreign, a))
	src := postText(t, c, path, workerGoal)
	var s runtime.ModelSpec
	select {
	case s = <-calls:
	case <-time.After(4 * time.Second):
		t.Fatal("未进入主模型")
	}
	last := s.Messages[len(s.Messages)-1].Content
	if !strings.Contains(strings.ReplaceAll(last, " ", ""), `"delegate_bots":["`+b+`"]`) || strings.Contains(last, foreign) {
		t.Fatal("候选范围错误")
	}
	if revoke {
		fixture(t, "update app.grants set constraints=constraints-'delegate_bots',revision=revision+1 where constraints->>'bot'='"+a+"'")
	}
	answer <- fmt.Sprintf(`{"task_description":"委托校对","actions":[{"op":"start","target_bot_id":"%s"}],"reply":"已派给对方。"}`, b)
	waitValue(t, "select count(*) from run.runs where id='"+s.RunID+"' and state<>'active'", "1")
	where := " from run.events where source='task_action' and root_id='" + s.RootID + "'"
	if revoke {
		stopCheck(t, "select count(*)"+where, "0")
		stopCheck(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"'", "0")
	} else {
		stopCheck(t, "select payload->>'status'"+where, "delegate_unavailable")
		replayDecision(t, src.ID)
		stopCheck(t, "select body from app.messages where reply_to_id='"+src.ID+"'", "暂时无法交给其他搭档。")
		for _, question := range []string{"我还能问吗", "你还在吗"} {
			answer <- `{"task_description":"","actions":[],"reply":"可以继续问。"}`
			ask := postText(t, c, path, question)
			waitValue(t, "select body from app.messages where reply_to_id='"+ask.ID+"'", "可以继续问。")
			select {
			case next := <-calls:
				if len(next.InputIDs) != 1 || next.InputIDs[0] != ask.ID {
					t.Fatal("追问串线")
				}
			case <-time.After(time.Second):
				t.Fatal("没有主模型记录")
			}
		}
	}
	stopCheck(t, "select count(*) from run.tasks where root_id='"+s.RootID+"' or owner_bot_id in ('"+a+"','"+b+"','"+foreign+"')", "0")
	stopCheck(t, "select children_started from run.root_scopes where id='"+s.RootID+"'", "0")
	stopCheck(t, "select count(*) from app.messages where sender_id in ('"+b+"','"+foreign+"')", "0")
	stopCheck(t, "select count(*) from run.effects where root_id='"+s.RootID+"' and kind='model'", "1")
	if len(calls) != 0 {
		t.Fatal("多余推理")
	}
	t.Log("派活请求", s.RequestID, "根", s.RootID, "撤回候选", revoke)
}

func testDelegateRoute(t *testing.T, kind string) {
	var route []string
	entered := make(chan runtime.ModelSpec, 2)
	release := make(chan struct{})
	targets := make(chan string, 4)
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.Purpose == "work" {
			entered <- s
			select {
			case <-release:
			case <-time.After(9 * time.Second):
			}
			return runtime.ModelReply{FinishReason: "stop", Text: originalResult}
		}
		if len(s.ToolSpecs) == 1 && s.ToolSpecs[0].Name == "SendMessage" {
			r := workReply(s)
			r.Call.Arguments = `{"body":"接收方仍可聊天。"}`
			return r
		}
		if strings.Contains(s.Messages[len(s.Messages)-1].Content, "继续追问") {
			return decisionReply(s, `{"task_description":"","actions":[],"reply":"还可以继续问。"}`)
		}
		if strings.Contains(s.Messages[len(s.Messages)-1].Content, "停掉委派") {
			return decisionReply(s, fmt.Sprintf(`{"task_description":"停止校对","actions":[{"op":"stop","task_id":"%s"}],"reply":"已停止。"}`, <-targets))
		}
		return decisionReply(s, fmt.Sprintf(`{"task_description":"委托校对","actions":[{"op":"start","target_bot_id":"%s"}],"reply":"已受理委派。"}`, <-targets))
	}}, "publish_complete", inspectionSlots(t))
	defer func() {
		select {
		case <-release:
		default:
			close(release)
		}
	}()
	path, origin := dmSetup(t, c)
	grantWorker(t, origin, 2)
	fixture(t, `update app.grants set constraints=constraints||'{"bots":6}',revision=revision+1 where constraints->>'bot'='`+origin+"'")
	hops := 1
	switch kind {
	case "third":
		hops = 3
	case "fourth":
		hops = 4
	case "cycle", "self":
		hops = 2
	}
	var dm string
	var assignments []map[string]any
	for i := 0; i < hops; i++ {
		b := c.create(t, random()).Bot
		dm = b.DM
		id := b.ID
		if kind == "cycle" && i == 1 {
			id = origin
		}
		if kind == "self" && i == 1 {
			id = route[0]
		}
		route = append(route, id)
		assignments = append(assignments, map[string]any{"bot": id, "assignment": fmt.Sprintf("校验第%d步", i+1), "version": 1, "accept": kind != "declined", "available": kind != "blocked"})
	}
	auth, _ := json.Marshal(map[string]any{"delegate_bots": route, "chat_bots": route, "delegate_route": assignments, "delegate_goal": "委托校对"})
	fixture(t, "update app.grants set actions=actions||array['task.delegate','task.accept'],constraints=constraints||'"+string(auth)+"',revision=revision+1 where constraints->>'bot'='"+origin+"'")
	targets <- route[0]
	fixture(t, "update run.worker_gate set slots=0")
	defer fixture(t, "update run.worker_gate set slots=256")
	startAt := time.Now()
	src := postText(t, c, path, workerGoal)
	root := fixture(t, "select origin from app.dm_inputs where source_id='"+src.ID+"'")
	q := " from run.tasks where root_id='" + root + "'"
	status := "accepted"
	if kind == "declined" || kind == "blocked" {
		status = kind
	}
	if kind == "cycle" || kind == "self" {
		status = "delegation_cycle"
	}
	if kind == "fourth" {
		status = "delegation_hop_limit"
	}
	waitValue(t, "select count(*) from run.events where source='task_action' and root_id='"+root+"'", "1")
	if got := fixture(t, "select payload->>'status' from run.events where source='task_action' and root_id='"+root+"'"); got != status {
		t.Fatalf("委派状态 %s，期望 %s", got, status)
	}
	receiptAt := time.Since(startAt)
	replayDecision(t, src.ID)
	if status != "accepted" {
		stopCheck(t, "select count(*)"+q, "0")
		return
	}
	stopCheck(t, "select count(*)"+q+" and kind='delegated' and (checkpoint->>'hop_count')::int+1=jsonb_array_length(checkpoint->'visited_bots')", fmt.Sprint(hops))
	stopCheck(t, "select children_started from run.root_scopes where id='"+root+"'", "0")
	stopCheck(t, "select count(*) from run.events where root_id='"+root+"' and source='DelegateBot'", fmt.Sprint(hops))
	stopCheck(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and body='已受理委派。'", "1")
	if kind == "forged" {
		// 故障注入模拟恢复前路径受损。禁止读取和领取。
		fixture(t, "update run.tasks set checkpoint=jsonb_set(checkpoint,'{visited_bots}','[]') where root_id='"+root+"' and kind='delegated'")
		waitValue(t, "select count(*)"+q+" and state='cancelled'", "2")
		stopCheck(t, "select children_started from run.root_scopes where id='"+root+"'", "0")
		return
	}
	fixture(t, "update run.worker_gate set slots=3")
	var s runtime.ModelSpec
	select {
	case s = <-entered:
	case <-time.After(4 * time.Second):
		t.Fatal("委派未认领")
	}
	if s.RootID != root || len(s.InputIDs) != 1 || s.InputIDs[0] != src.ID || !strings.Contains(s.Messages[1].Content, workerGoal) || !strings.Contains(s.Messages[1].Content, fmt.Sprintf("校验第%d步", hops)) {
		t.Fatal("输入或根不符")
	}
	stopCheck(t, "select x.bot_id from run.runs a join run.sessions x on x.id=a.session_id where a.id='"+s.RunID+"' and x.kind='child'", route[hops-1])
	stopCheck(t, "select children_started from run.root_scopes where id='"+root+"'", "1")
	if kind == "revoke" || kind == "stop" {
		if kind == "revoke" {
			fixture(t, "update app.grants set constraints=constraints-'delegate_route',revision=revision+1 where constraints->>'bot'='"+origin+"'")
		} else {
			targets <- fixture(t, "select id"+q+" and kind='work'")
			postText(t, c, path, "停掉委派")
		}
		waitValue(t, "select count(*)"+q+" and state='cancelled' and cancel_epoch=1", "3")
		close(release)
		stopCheck(t, "select count(*) from run.effects where root_id='"+root+"' and state='unknown'", "1")
		stopCheck(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and body='"+originalResult+"'", "0")
		return
	}
	if kind == "direct" {
		t.Log("提交到回执观察", receiptAt, "工作者认领观察", time.Since(startAt))
		for _, qtext := range []string{"继续追问一", "继续追问二"} {
			at := time.Now()
			follow := postText(t, c, path, qtext)
			waitValue(t, "select body from app.messages where reply_to_id='"+follow.ID+"'", "还可以继续问。")
			t.Log("追问到可见消息", time.Since(at))
			stopCheck(t, "select state from run.runs where id='"+s.RunID+"'", "active")
		}
	}
	ask := postText(t, c, "/api/rooms/"+dm+"/messages", "你在线吗")
	waitValue(t, "select body from app.messages where reply_to_id='"+ask.ID+"'", "接收方仍可聊天。")
	close(release)
	waitValue(t, "select count(*)"+q+" and state='succeeded'", fmt.Sprint(2+hops))
	stopCheck(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and sender_id='"+origin+"' and body='"+originalResult+"'", "1")
	stopCheck(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"'", "2")
	t.Log("root", root, "worker", s.RunID, "hops", hops)
}

func testPeerMail(t *testing.T) {
	for _, kind := range []string{"ack", "question", "fyi"} {
		t.Run(kind, func(t *testing.T) {
			text := "谢谢。"
			if kind == "fyi" {
				text = "文件进度已更新。"
			}
			if kind == "question" {
				text = "谢谢，你现在能接收协作请求吗？"
			}
			c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
				if s.Purpose == "work" {
					if len(s.ToolSpecs) != 0 || !strings.Contains(s.Messages[1].Content, text) {
						t.Error("来信越权或缺原文")
					}
					return runtime.ModelReply{FinishReason: "stop", Text: text}
				}
				if len(s.ToolSpecs) != 1 || strings.Contains(s.ToolSpecs[0].InputSchema, "SendToAgent") {
					t.Error("聊天不能发信")
				}
				return decisionReply(s, `{"task_description":"转交获准的来信","actions":[{"op":"start"}],"reply":"已受理。"}`)
			}}, "publish_complete")
			path, bot := dmSetup(t, c)
			other := c.create(t, random()).Bot.ID

			grantWorker(t, bot, 1)
			request := "向指定联系人转交以下原文并发我一份。" + text
			allowWork(t, bot, request)
			auth, _ := json.Marshal(map[string]any{"delegate_bots": []string{other}, "peer": map[string]any{"to": other, "kind": kind, "text": text, "priority": 1, "version": 1, "question": "receive_capability"}})
			fixture(t, "update app.grants set actions=actions||array['peer.send','peer.receive'],constraints=constraints||'"+string(auth)+"',revision=revision+1 where constraints->>'bot'='"+bot+"'")
			if kind == "fyi" {
				fixture(t, "insert into run.events(tenant_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,payload,payload_hash,state,foreground) select tenant_id,tenant_id,id,'runtime','human_wait','input',id::text,d,encode(sha256(convert_to(d::text,'UTF8')),'hex'),'ready',true from app.bots cross join (select '{\"schema_version\":1}'::jsonb d) v where id='"+other+"'")
			}
			src := postText(t, c, path, request)
			root := fixture(t, "select origin from app.dm_inputs where source_id='"+src.ID+"'")
			q := " from run.events where root_id='" + root + "'"
			if kind == "fyi" {
				waitValue(t, "select count(*)"+q+" and source='peer_mail' and state='parked'", "1")
				time.Sleep(550 * time.Millisecond)
				stopCheck(t, "select count(*)"+q+" and source='peer_read'", "0")
				fixture(t, "update run.events set state='dead' where source='human_wait' and bot_id='"+other+"'")
			}
			waitValue(t, "select count(*)"+q+" and source='peer_read' and bot_id='"+other+"'", "1")
			replayDecision(t, src.ID)
			waitValue(t, "select state from run.root_scopes where id='"+root+"'", "closed")
			n := "0"
			if kind == "question" {
				n = "1"
				waitValue(t, "select count(*)"+q+" and source='peer_read' and bot_id='"+bot+"'", "1")
			}
			stopCheck(t, "select count(*)"+q+" and source='peer_mail' and kind='reply' and bot_id='"+bot+"'", n)
			stopCheck(t, "select count(*)"+q+" and source='peer_mail' and bot_id='"+other+"' and priority>0 and payload->>'text'='"+text+"'", "1")
			stopCheck(t, "select count(*) from run.tasks where root_id='"+root+"' and kind='delegated'", "0")
			stopCheck(t, "select count(*) from run.effects where root_id='"+root+"' and kind='model'", "2")
		})
	}
}

// 同一私聊内先讨论再确认，下一条可直接点名搭档。子会话不能收到整段历史。
func TestChatExperience(t *testing.T) {
	buddy := make(chan string, 1)
	calls := make(chan runtime.ModelSpec, 8)
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		calls <- s
		if s.Purpose == "work" {
			return runtime.ModelReply{FinishReason: "stop", Text: "交付完成"}
		}
		last := s.Messages[len(s.Messages)-1].Content
		switch {
		case strings.Contains(last, "开始啊"):
			return decisionReply(s, `{"task_description":"轻松护眼小习惯，五页逐页文案","actions":[{"op":"start"}],"reply":"已受理。"}`)
		case strings.Contains(last, "搭档"):
			return decisionReply(s, fmt.Sprintf(`{"task_description":"仅回复 hi","actions":[{"op":"start","target_bot_id":"%s"}],"reply":"已交办。"}`, <-buddy))
		default:
			return decisionReply(s, `{"task_description":"","actions":[],"reply":"做五页轻松护眼小习惯，开始吗？"}`)
		}
	}}, "publish_complete", inspectionSlots(t))
	path, a := dmSetup(t, c)
	b := c.create(t, random()).Bot
	buddy <- b.ID
	grantWorker(t, a, 3)
	room := strings.Split(path, "/")[3]
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['dm.history','task.chat_text','task.delegate','task.accept'],
 constraints=(constraints-'work_hash')||'{"chat_room":"%s","work_tokens":16384,"delegate_bots":["%s"],"delegate_route":[{"bot":"%s","version":1,"accept":true,"available":true,"assignment":"按原文完成委派"}]}',revision=revision+1 where constraints->>'bot'='%s'`, room, b.ID, b.ID, a))
	next := func() runtime.ModelSpec {
		select {
		case s := <-calls:
			return s
		case <-time.After(5 * time.Second):
			t.Fatal("未收到模型调用")
			return runtime.ModelSpec{}
		}
	}
	first := postText(t, c, path, "私聊标记，帮我规划一个简单演示稿")
	next()
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+first.ID+"'", "1")
	for i, txt := range []string{"开始啊", "让创意搭档给我发句hi"} {
		src := postText(t, c, path, txt)
		main := next()
		if main.Purpose != "dm.reply" || len(main.Messages) < 3 || !strings.Contains(main.Messages[1].Content, "轻松护眼") {
			t.Fatal("没有带上本会话已发布的方案")
		}
		waitValue(t, "select payload->>'status' from run.events where source='task_action' and root_id='"+main.RootID+"'", "accepted")
		worker := next()
		if worker.Purpose != "work" || len(worker.InputIDs) != 1 || worker.InputIDs[0] != src.ID || len(worker.Messages) != 2 || strings.Contains(worker.Messages[1].Content, "私聊标记") {
			t.Fatal("工作上下文越界")
		}
		want := a
		if i == 0 && !strings.Contains(worker.Messages[1].Content, "轻松护眼") {
			t.Fatal("工作者未获得已确认的目标")
		}
		if i == 1 {
			want = b.ID
			if strings.Contains(worker.Messages[1].Content, "轻松护眼") {
				t.Fatal("接收方看到无关方案")
			}
		}
		waitValue(t, "select count(*) from run.tasks where root_id='"+main.RootID+"' and kind='child' and owner_bot_id='"+want+"' and state='succeeded'", "1")
		waitValue(t, "select count(*) from run.tasks where root_id='"+main.RootID+"' and kind='work' and state='succeeded'", "1")
	}
}

// 原文授权不能被范围授权覆盖，范围也不能从同一个账号的另一个房间借用。
func TestChatTextBoundary(t *testing.T) {
	for _, kind := range []string{"no_scope", "other_room", "legacy_hash", "fixed_goal", "revoked"} {
		t.Run(kind, func(t *testing.T) {
			bID := make(chan string, 1)
			main := make(chan runtime.ModelSpec, 1)
			c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
				if s.Purpose != "dm.reply" {
					t.Error("越权调用", s.Purpose)
					return runtime.ModelReply{}
				}
				main <- s
				select {
				case id := <-bID:
					return decisionReply(s, fmt.Sprintf(`{"task_description":"未批准的新目标","actions":[{"op":"start","target_bot_id":"%s"}],"reply":"已派活。"}`, id))
				case <-time.After(4 * time.Second):
					return runtime.ModelReply{}
				}
			}}, "publish_complete", inspectionSlots(t))
			path, a := dmSetup(t, c)
			b := c.create(t, random()).Bot
			grantWorker(t, a, 2)
			room := strings.Split(path, "/")[3]
			if kind == "other_room" {
				room = b.DM
			}
			fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['task.delegate','task.accept','task.chat_text'],
 constraints=constraints||'{"chat_room":"%s","delegate_bots":["%s"],"delegate_route":[{"bot":"%s","version":1,"accept":true,"available":true,"assignment":"仅完成原文"}]}',revision=revision+1 where constraints->>'bot'='%s'`, room, b.ID, b.ID, a))
			edit := "constraints=constraints-'work_hash'"
			switch kind {
			case "legacy_hash":
				edit = "constraints=constraints"
			case "fixed_goal":
				edit += `||'{"delegate_goal":"固定目标"}'`
			case "no_scope":
				edit += ",actions=array_remove(actions,'task.chat_text')"
			}
			fixture(t, "update app.grants set "+edit+",revision=revision+1 where constraints->>'bot'='"+a+"'")
			postText(t, c, path, "新任务")
			var s runtime.ModelSpec
			select {
			case s = <-main:
			case <-time.After(4 * time.Second):
				t.Fatal("未进入主模型")
			}
			if kind == "revoked" {
				fixture(t, "update app.grants set revision=revision+1,actions=array_remove(actions,'task.chat_text') where constraints->>'bot'='"+a+"'")
			}
			bID <- b.ID
			waitValue(t, "select count(*) from run.runs where id='"+s.RunID+"' and state<>'active'", "1")
			if kind != "revoked" {
				stopCheck(t, "select payload->>'status' from run.events where source='task_action' and root_id='"+s.RootID+"'", "delegate_unavailable")
			}
			stopCheck(t, "select count(*) from run.tasks where root_id='"+s.RootID+"'", "0")
			stopCheck(t, "select count(*) from run.effects where root_id='"+s.RootID+"' and kind='model'", "1")
		})
	}
}

// 交付身份和房间由本次授权约束。工作者只有独立会话，不借用接收方聊天历史。
func TestRecipientDM(t *testing.T) {
	for _, kind := range []string{"direct", "origin", "no_permission", "room_changed", "revoked", "long_text"} {
		t.Run(kind, func(t *testing.T) {
			answer := make(chan string, 1)
			started := make(chan runtime.ModelSpec, 2)
			hold := make(chan struct{})
			defer func() {
				select {
				case <-hold:
				default:
					close(hold)
				}
			}()
			c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
				if s.Purpose == "work" {
					started <- s
					select {
					case <-hold:
					case <-time.After(6 * time.Second):
						return runtime.ModelReply{}
					}
					return runtime.ModelReply{FinishReason: "stop", Text: "hi，来自搭档"}
				}
				if len(s.ToolSpecs) != 1 || s.ToolSpecs[0].Name != "TaskAction" {
					t.Error("多余的模型调用")
					return runtime.ModelReply{}
				}
				if kind != "no_permission" && kind != "long_text" && !strings.Contains(s.ToolSpecs[0].InputSchema, "recipient_dm") {
					t.Error("主模型没有私聊交付选项")
				}
				select {
				case raw := <-answer:
					return decisionReply(s, raw)
				case <-time.After(3 * time.Second):
					return runtime.ModelReply{}
				}
			}}, "publish_complete", inspectionSlots(t))
			path, a := dmSetup(t, c)
			b := c.create(t, random()).Bot
			grantWorker(t, a, 3)
			room := strings.Split(path, "/")[3]
			actions := "'task.accept','task.delegate','task.chat_text','dm.history'"
			if kind != "no_permission" {
				actions += ",'task.reply_dm'"
			}
			fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array[%s],
 constraints=(constraints-'work_hash')||'{"chat_room":"%s","work_tokens":16384,"text_output":1536,"delegate_bots":["%s"],"chat_bots":["%s"],"delegate_route":[{"bot":"%s","version":1,"available":true,"accept":true,"assignment":"按原文回复"}]}',revision=revision+1 where constraints->>'bot'='%s'`, actions, room, b.ID, b.ID, b.ID, a))
			delivery := "recipient_dm"
			if kind == "origin" {
				delivery = "origin"
			}
			op := fmt.Sprintf(`{"op":"start","target_bot_id":"%s","delivery":"%s"}`, b.ID, delivery)
			if kind == "long_text" {
				op = `{"op":"start"}`
			}
			answer <- `{"task_description":"清楚回复用户","actions":[` + op + `],"reply":"收到。"}`
			src := postText(t, c, path, "请搭档在自己的聊天里发一句问候")
			root := fixture(t, "select origin from app.dm_inputs where source_id='"+src.ID+"'")
			q := " from app.messages where sender_kind='bot' and room_id='" + b.DM + "'"
			if kind == "no_permission" {
				waitValue(t, "select count(*) from run.runs where root_id='"+root+"' and state<>'active'", "1")
				stopCheck(t, "select count(*) from run.tasks where root_id='"+root+"'", "0")
				stopCheck(t, "select count(*)"+q, "0")
				return
			}
			var s runtime.ModelSpec
			select {
			case s = <-started:
			case <-time.After(4 * time.Second):
				t.Fatal("没有领取")
			}
			waitValue(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and sender_id='"+a+"'", "1")
			if kind == "room_changed" {
				fixture(t, "update app.rooms set revision=revision+1 where id='"+b.DM+"'")
			}
			if kind == "revoked" {
				fixture(t, "update app.grants set revision=revision+1,actions=array_remove(actions,'task.reply_dm') where constraints->>'bot'='"+a+"'")
			}
			close(hold)
			if kind == "room_changed" || kind == "revoked" {
				waitValue(t, "select count(*) from run.runs where id='"+s.RunID+"' and state<>'active'", "1")
				stopCheck(t, "select count(*) from app.messages where room_id in ('"+room+"','"+b.DM+"') and body='hi，来自搭档'", "0")
				return
			}
			waitValue(t, "select count(*) from run.tasks where root_id='"+root+"' and kind='work' and state='succeeded'", "1")
			stopCheck(t, "select count(*) from app.messages where room_id in ('"+room+"','"+b.DM+"') and body='hi，来自搭档'", "1")
			stopCheck(t, "select count(*) from run.effects where root_id='"+root+"' and kind='model'", "2")
			if kind == "direct" {
				stopCheck(t, "select count(*)"+q+" and reply_to_id is null and sender_id='"+b.ID+"' and body='hi，来自搭档'", "1")
				stopCheck(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"'", "1")
				stopCheck(t, "select count(*) from app.visible_events where stream_id='"+b.DM+"' and event_type='message.published' and payload ? 'via_bot'", "1")
				replayDecision(t, src.ID)
				stopCheck(t, "select count(*)"+q, "1")
			} else {
				stopCheck(t, "select count(*)"+q, "0")
				stopCheck(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and sender_id='"+a+"'", "2")
				if kind == "long_text" && s.OutputLimit != 1536 {
					t.Fatal("长文字额度未生效", s.OutputLimit)
				}
			}
		})
	}
}
