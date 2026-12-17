package live

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
)

func makeGroup(t *testing.T, c client, ids ...string) string {
	t.Helper()
	members, e := json.Marshal(ids)
	check(t, e)
	var group struct {
		ID string `json:"room_id"`
	}
	body := fmt.Sprintf(`{"version":1,"title":"出行讨论","bots":%s}`, members)
	read(t, c.call(t, "/api/groups", random(), body, 200), &group)
	if len(group.ID) != 36 {
		t.Fatal("missing group")
	}
	return group.ID
}
func groupInput(t *testing.T, c client, room, body string, mentions ...string) accepted {
	t.Helper()
	m, e := json.Marshal(append([]string{}, mentions...))
	check(t, e)
	path := "/api/rooms/" + room + "/messages"
	k, request := random(), fmt.Sprintf(`{"version":1,"body":%q,"mentions":%s}`, body, m)
	var a, b accepted
	read(t, c.call(t, path, k, request, 202), &a)
	read(t, c.call(t, path, k, request, 202), &b)
	if a != b || a.ID == "" {
		t.Fatal("replay")
	}
	return a
}
func TestT1202(t *testing.T) {
	if os.Getenv("WEB_SESSION") == "groups-live" {
		t.Run("preview", groupBrowser)
		return
	}
	if os.Getenv("WEB_SESSION") == "groups-check" || os.Getenv("WEB_SESSION") == "groups-members" || os.Getenv("WEB_SESSION") == "groups-dm-members" || os.Getenv("WEB_SESSION") == "groups-context" {
		t.Run("openai", groupBrowser)
		return
	}
	if os.Getenv("WEB_SESSION") == "groups" {
		t.Run("browser", groupBrowser)
		return
	}
	for _, mode := range []string{"handoff", "silent"} {
		t.Run(mode, func(t *testing.T) { groupHandoff(t, mode == "silent") })
	}
	t.Run("manage", testGroupManagement)
	t.Run("group_followup", testGroupFollowup)
	t.Run("member_turn", testGroupMemberTurn)
	t.Run("group_origin", testGroupOrigin)
	t.Run("dm_members", testDirectMembers)
	t.Run("dm_member_history", testMemberHistory)
	t.Run("direct_reaction", testDirectReaction)
	t.Run("action_reaction", testActionReaction)
	t.Run("direct_group", testDirectGroup)
	t.Run("group_action_replay", testGroupActionReplay)
	t.Run("group_revoked", testGroupRevoked)
	t.Run("personal", func(t *testing.T) {
		calls := make(chan runtime.ModelSpec, 12)
		replies := make(chan string, 12)
		c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
			calls <- s
			select {
			case r := <-replies:
				if r == "这轮说完了" {
					return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "call_" + s.RequestID, Name: "SendMessage", Arguments: `{"body":"你们好！","reaction":null,"continue_discussion":false}`}}
				}
				if r == "👍" {
					return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "call_" + s.RequestID, Name: "SendMessage", Arguments: `{"body":"","reaction":"👍"}`}}
				}
				return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "call_" + s.RequestID, Name: "SendMessage", Arguments: fmt.Sprintf(`{"body":%q}`, r)}}
			case <-t.Context().Done():
				return runtime.ModelReply{}
			}
		}}, "publish_complete")
		dm, a := dmSetup(t, c)
		b, d := c.create(t, random()).Bot, c.create(t, random()).Bot
		c.rename(t, b.ID, random(), `{"version":1,"name":"Tina","expected_revision":1}`, 200)
		members := fmt.Sprintf(`["%s","%s","%s"]`, a, b.ID, d.ID)
		create := fmt.Sprintf(`{"version":1,"title":"旅行","bots":%s}`, members)
		c.expect(t, "/api/groups", random(), create, 403)
		fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['group.chat'],constraints=constraints||'{"group_bots":%s}',revision=revision+1 where constraints->>'bot'='%s'`, members, a))
		room := makeGroup(t, c, a, b.ID, d.ID)
		if room == b.DM || room != makeGroup(t, c, d.ID, b.ID, a) {
			t.Fatal("group identity")
		}
		path := "/api/rooms/" + room + "/messages"
		c.expect(t, "/api/groups", random(), strings.Replace(create, `"title"`, `"users":[],"title"`, 1), 422)
		other := separate(t, c)
		other.register(t, random()[:18]+"@example.invalid", random())
		other.expect(t, path, "", "", 404)
		next := func(reply string) string {
			t.Helper()
			select {
			case spec := <-calls:
				if len(spec.Messages) == 0 {
					t.Fatal("empty")
				}
				if reply != "" {
					replies <- reply
				}
				return spec.Messages[len(spec.Messages)-1].Content
			case <-time.After(5 * time.Second):
				t.Fatal("no group turn", fixture(t, "select state,last_error from run.events;select state,phase from run.runs;select kind,state from run.effects;select wave from app.rooms where id='"+room+"'"))
				return ""
			}
		}
		done := func(id string) {
			t.Helper()
			waitValue(t, "select wave#>>'{current,state}' from app.rooms where id='"+id+"'", "closed")
		}
		first := accept(t, c, dm)
		next("赤茶色酒店")
		waitValue(t, "select count(*) from app.messages where reply_to_id='"+first.ID+"'", "1")
		c.expect(t, path, random(), fmt.Sprintf(`{"version":1,"body":"引用","reply_to_id":"%s","mentions":[]}`, first.ID), 404)
		c.expect(t, path, random(), fmt.Sprintf(`{"version":1,"body":"伪造","mentions":["%s"]}`, room), 403)
		m := groupInput(t, c, room, "上次说的酒店，继续", d.ID, b.ID, a, b.ID)
		if !strings.Contains(next("Pass"), "赤茶色酒店") {
			t.Fatal("missing personal Main")
		}
		if strings.Contains(next("（Pass）。"), "赤茶色酒店") {
			t.Fatal("other Main leaked")
		}
		next("Pass")
		done(room)
		if fixture(t, "select count(*) from app.messages where room_id='"+room+"'") != "1" {
			t.Fatal("Pass created message")
		}
		c.expect(t, path+"/"+m.ID, "", "", 200)
		c.expect(t, dm+"/"+m.ID, "", "", 404)
		reaction := fmt.Sprintf(`{"version":1,"message_id":"%s","emoji":"👍","active":true}`, m.ID)
		k := random()
		for range 2 {
			c.expect(t, "/api/rooms/"+room+"/reactions", k, reaction, 200)
		}
		c.expect(t, "/api/rooms/"+room+"/reactions", k, strings.Replace(reaction, "true", "false", 1), 409)
		groupInput(t, c, room, "Tina 看看")
		next("pass 是通行证")
		next("Pass")
		done(room)
		var feed struct {
			Messages []struct {
				Body      string
				Sender    string `json:"sender_id"`
				Reactions []any
			}
		}
		read(t, c.call(t, path, "", "", 200), &feed)
		if len(feed.Messages) != 3 || len(feed.Messages[0].Reactions) != 1 || feed.Messages[2].Sender != b.ID {
			t.Fatal("implicit mention, reaction or literal pass", feed)
		}
		reactTo := postText(t, c, path, "只点表情")
		next("👍")
		next("Pass")
		next("Pass")
		done(room)
		if fixture(t, "select message_revision,reactions->0->>'actor',reactions->0->>'emoji' from app.messages where id='"+reactTo.ID+"'") != "1|"+a+"|👍" ||
			fixture(t, "select count(*) from app.messages where reply_to_id='"+reactTo.ID+"'") != "0" {
			t.Fatal("group reaction")
		}
		if fixture(t, "select count(*) from app.visible_events where stream_id='"+room+"' and event_type='message.reaction'") != "2" {
			t.Fatal("reaction replay")
		}
		greet := groupInput(t, c, room, "大家好", a, b.ID)
		next("这轮说完了")
		next("这轮说完了")
		done(room)
		waitValue(t, "select count(*),count(distinct sender_id) from app.messages where reply_to_id='"+greet.ID+"'", "2|2")
		second := makeGroup(t, c, b.ID, d.ID)
		groupInput(t, c, second, "接着刚才的术语", b.ID)
		if !strings.Contains(next("Pass"), "pass 是通行证") {
			t.Fatal("lost context")
		}
		done(second)
		groupInput(t, c, room, "帮我记住下一站", a)
		next("下一站西湖")
		next("Pass")
		done(room)
		follow := postText(t, c, dm, "刚才说的下一站在哪里")
		if !strings.Contains(next("西湖"), "下一站西湖") {
			t.Fatal("missing return to DM")
		}
		waitValue(t, "select count(*) from app.messages where reply_to_id='"+follow.ID+"'", "1")
		groupInput(t, c, room, "全员")
		next("")
		groupInput(t, c, room, "插话", d.ID)
		replies <- "旧波迟到"
		next("Pass")
		done(room)
		if fixture(t, "select count(*) from app.messages where room_id='"+room+"' and body='旧波迟到'") != "0" {
			t.Fatal("stale wave published")
		}
		groupInput(t, c, room, "没有提及")
		for range 3 {
			next("Pass")
		}
		done(room)
		if len(calls) != 0 {
			t.Fatal("duplicate member")
		}
		// 两台设备同时重放同一组多提及，只领一次发言权。
		result := make(chan accepted, 2)
		body := fmt.Sprintf(`{"version":1,"body":"并发","mentions":["%s","%s","%s"]}`, a, b.ID, a)
		key := random()
		for range 2 {
			req, err := http.NewRequest("POST", c.url+path, strings.NewReader(body))
			check(t, err)
			req.Header.Set("Content-Type", "application/json")
			req.Header.Set("Origin", c.url)
			req.Header.Set("Idempotency-Key", key)
			go func() {
				var x accepted
				if r, e := c.Do(req); e == nil {
					defer r.Body.Close()
					if r.StatusCode == 202 {
						_ = json.NewDecoder(r.Body).Decode(&x)
					}
				}
				result <- x
			}()
		}
		x, y := <-result, <-result
		if x.ID == "" || x != y {
			t.Fatal("concurrent receipts", x, y)
		}
		next("Pass")
		next("Pass")
		done(room)
		// 旧角色、其他主体和隐藏资料都不能通过引用引入。直接变更成员也必须失败。
		fixture(t, fmt.Sprintf(`do $$ begin
		  insert into app.room_members(tenant_id,room_id,principal_tenant_id,user_id,role,state)
		   select tenant_id,id,tenant_id,uuidv7(),'owner','active' from app.rooms where id='%s';
		  raise exception 'second reader';
		 exception when insufficient_privilege then null;end $$;`, room))
		if fixture(t, "select count(*) from app.room_members where room_id='"+room+"' and user_id is not null") != "1" {
			t.Fatal("second reader")
		}
		// 第一名无额度时不能轮询下一位，也不能把原因写进群。
		fixture(t, "update app.quota_periods set limit_units=used_units+reserved_units where tenant_id=(select tenant_id from app.rooms where id='"+room+"')")
		last := groupInput(t, c, room, "额度围栏")
		done(room)
		if len(calls) != 0 || fixture(t, "select wave#>>'{current,reason}',wave#>>'{current,bot}',wave#>>'{current,published}' from app.rooms where id='"+room+"'") != "quota|"+a+"|0" || fixture(t, "select count(*) from run.root_scopes where authority_snapshot->>'source'='"+last.ID+"'") != "1" {
			t.Fatal("quota", fixture(t, "select wave from app.rooms where id='"+room+"'"))
		}
		if fixture(t, "select count(*) from app.visible_events where stream_id='"+room+"' and payload::text like '%quota%'") != "0" {
			t.Fatal("shared quota")
		}
		// 付款方单独收取通知。刷新、重新收尾不能新增通知或公开消息。
		for range 2 {
			var view struct {
				Notices []struct {
					Room   string `json:"room_id"`
					Source string `json:"source_id"`
					Code   string
				}
				Groups []struct {
					Room string `json:"room_id"`
				}
			}
			read(t, c.call(t, "/api/groups", "", "", 200), &view)
			if len(view.Notices) != 1 || view.Notices[0].Room != room || view.Notices[0].Source != last.ID || view.Notices[0].Code != "group_quota" || len(view.Groups) != 2 {
				t.Fatal("missing or duplicated payer notice", view)
			}
			fixture(t, "select app.reap_groups()")
		}
		other.expect(t, "/api/groups", "", "", 403)
		fixture(t, "update app.grants set actions=array_remove(actions,'group.chat'),revision=revision+1 where constraints->>'bot'='"+a+"'")
		c.expect(t, "/api/groups", "", "", 403)
		t.Log("private quota notice", room, last.ID)
	})
	t.Run("limits", testGroupLimits)
	t.Run("dm_first", func(t *testing.T) { testDMFirst(t, 0) })
	t.Run("dm_attempt_limit", func(t *testing.T) { testDMFirst(t, 2) })
}

// 用户贴表情只更新消息元数据，不唤醒模型，也不生成引用或消费新额度。
func testDirectReaction(t *testing.T) {
	var calls atomic.Int32
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		args := `{"body":"收到了"}`
		switch calls.Add(1) {
		case 2:
			if !strings.Contains(s.ToolSpecs[0].InputSchema, "reaction") {
				t.Error("missing reaction capability")
			}
			args = `{"body":"","reaction":"❤️"}`
		case 3:
			if len(s.InputIDs) != 1 {
				t.Error("previous reaction retried")
			}
			args = `{"body":"","reaction":"👎"}`
		}
		return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "call_" + s.RequestID, Name: "SendMessage", Arguments: args}}
	}}, "publish_complete")
	path, a := dmSetup(t, c)
	room := strings.Split(path, "/")[3]
	first := postText(t, c, path, "你好")
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+first.ID+"'", "1")
	id := fixture(t, "select id from app.messages where reply_to_id='"+first.ID+"'")
	endpoint := strings.TrimSuffix(path, "messages") + "reactions"
	k := random()
	body := fmt.Sprintf(`{"version":1,"message_id":"%s","emoji":"👎","active":true}`, id)
	c.expect(t, endpoint, k, body, 200)
	c.expect(t, endpoint, k, body, 200)
	c.expect(t, endpoint, random(), body, 200)
	off := strings.Replace(body, "true", "false", 1)
	c.expect(t, endpoint, k, off, 409)
	c.expect(t, endpoint, random(), strings.Replace(body, "👎", "bad", 1), 422)
	c.expect(t, endpoint, random(), strings.Replace(body, id, first.ID, 1), 404)
	wrong := c.create(t, random()).Bot.DM
	c.expect(t, strings.Replace(endpoint, room, wrong, 1), random(), body, 404)
	query := "select count(*) from app.visible_events where event_type='message.reaction' and stream_id='" + room + "'"
	waitValue(t, query, "1")
	// 换表情应替换原选择。迟到的旧取消和原键重放都不能覆盖新选择。
	c.expect(t, endpoint, random(), strings.Replace(body, "👎", "😂", 1), 200)
	choice := "select jsonb_array_length(reactions),reactions->-1->>'emoji' from app.messages where id='" + id + "'"
	if fixture(t, choice) != "1|😂" {
		t.Fatal("reaction not exclusive")
	}
	c.expect(t, endpoint, random(), off, 200)
	c.expect(t, endpoint, k, body, 200)
	waitValue(t, choice, "1|😂")
	c.expect(t, endpoint, random(), strings.Replace(off, "👎", "😂", 1), 200)
	waitValue(t, query, "3")
	waitValue(t, "select message_revision,jsonb_array_length(reactions) from app.messages where id='"+id+"'", "1|0")
	if calls.Load() != 1 {
		t.Fatal("reaction triggered inference")
	}
	for _, emoji := range []string{"❤️", "👎"} {
		src := postText(t, c, path, "请贴"+emoji)
		waitValue(t, "select reactions->0->>'actor',reactions->0->>'emoji' from app.messages where id='"+src.ID+"'", a+"|"+emoji)
	}
	waitValue(t, "select count(*) from app.messages where room_id='"+room+"'", "4")
	waitValue(t, query, "5")
	fixture(t, "update app.grants set actions=array_remove(actions,'message.send'),revision=revision+1 where constraints->>'bot'='"+a+"'")
	c.expect(t, endpoint, random(), body, 403)
}

func testActionReaction(t *testing.T) {
	c, path, bot, _, replies := actionSession(t, "")
	replies <- `{"task_description":"","actions":[],"reply":"","reaction":"🎉"}`
	m := postText(t, c, path, "庆祝一下")
	waitValue(t, "select reactions->0->>'actor',reactions->0->>'emoji' from app.messages where id='"+m.ID+"'", bot+"|🎉")
	replayDecision(t, m.ID)
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+m.ID+"'", "0")
	waitValue(t, "select count(*) from run.tasks where root_id=(select origin from app.dm_inputs where source_id='"+m.ID+"')", "0")
}

// 只允许按私聊当轮的明确提名变更成员，复查原回执不会再次执行。
func testDirectMembers(t *testing.T) {
	calls := make(chan runtime.ModelSpec, 8)
	replies := make(chan string, 8)
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		calls <- s
		select {
		case args := <-replies:
			return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "call_" + s.RequestID, Name: "SendMessage", Arguments: args}}
		case <-t.Context().Done():
			return runtime.ModelReply{}
		}
	}}, "publish_complete")
	dm, a := dmSetup(t, c)
	b, d := c.create(t, random()).Bot, c.create(t, random()).Bot
	c.rename(t, b.ID, random(), `{"version":1,"name":"小舟","expected_revision":1}`, 200)
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['group.chat','group.post'],constraints=constraints||'{"group_bots":["%s","%s","%s"]}',revision=revision+1 where constraints->>'bot'='%s'`, a, b.ID, d.ID, a))
	room := makeGroup(t, c, a, d.ID)
	fixture(t, "update app.rooms set title='项目讨论' where id='"+room+"'")
	command := "把小舟拉到项目讨论群吧"
	ask := func(body, action string) accepted {
		t.Helper()
		src := postText(t, c, dm, body)
		select {
		case s := <-calls:
			if len(s.ToolSpecs) != 1 || strings.Contains(s.ToolSpecs[0].InputSchema, "member_change") != (action != "") ||
				action != "" && !strings.Contains(s.ToolSpecs[0].InputSchema, action+":"+b.ID) {
				t.Fatal("invalid private member capability", action, s.OutputMode, "inputs", len(s.InputIDs), "messages", len(s.Messages))
			}
		case <-time.After(5 * time.Second):
			t.Fatal("missing direct member call")
		}
		return src
	}
	plain := func(body string) {
		src := ask(body, "")
		replies <- `{"body":"请核对群名。","reaction":null,"create_group":null}`
		waitValue(t, "select count(*) from app.dm_inputs where source_id='"+src.ID+"' and answer_id is not null", "1")
	}
	plain(command)
	fixture(t, "update app.grants set actions=actions||array['group.manage'],revision=revision+1 where constraints->>'bot'='"+a+"'")
	plain("把小舟加到群里")
	other := makeGroup(t, c, d.ID)
	plain("把小舟拉到出行讨论")
	count := "select count(*) from app.room_members where room_id='" + room + "' and bot_id='" + b.ID + "'"
	post := func(op string) string {
		return fmt.Sprintf(`{"body":"OK","reaction":null,"member_change":"%s:%s","create_group":null,"post_group":null}`, op, b.ID)
	}
	for _, op := range []string{"add", "remove"} {
		src := ask(map[string]string{"add": command, "remove": "请把小舟移出项目讨论群"}[op], op)
		replies <- post(op)
		waitValue(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and room_id='"+strings.Split(dm, "/")[3]+"' and body like '%小舟%' and body like '%项目讨论%'", "1")
		waitValue(t, count, map[string]string{"add": "1", "remove": "0"}[op])
		row := strings.Split(fixture(t, "select a.id,a.claim_owner,a.claim_generation,f.request_id,f.call_id,x.id from run.runs a join run.effects f on f.originating_run_id=a.id join app.messages x on x.effect_id=f.id where x.reply_to_id='"+src.ID+"'"), "|")
		if len(row) != 6 {
			t.Fatal("missing private receipt")
		}
		pool := runtimePool(t)
		var confirmed string
		check(t, pool.QueryRow(t.Context(), "select run.send_receipt($1,$2,$3::text::bigint,$4,$5)->>'message_id'", row[0], row[1], row[2], row[3], row[4]).Scan(&confirmed))
		pool.Close()
		if confirmed != row[5] {
			t.Fatal("member change replay")
		}
	}
	fixture(t, "update app.rooms set title='项目讨论' where id='"+other+"'")
	plain(command)
	fixture(t, "update app.rooms set title='别的群' where id='"+other+"'")
	plain("把小舟拉到项目讨论和别的群")
	// 私聊管理独立于群发权限。原群版本变化、管理撤权均不得改人或报成功。
	fixture(t, "update app.grants set actions=array_remove(actions,'group.post'),revision=revision+1 where constraints->>'bot'='"+a+"'")
	stale := func(change string) string {
		t.Helper()
		src := ask(command, "add")
		fixture(t, change)
		replies <- strings.Replace(post("add"), `,"post_group":null`, "", 1)
		waitValue(t, "select count(*) from run.runs where root_id=(select origin from app.dm_inputs where source_id='"+src.ID+"') and state<>'active'", "1")
		waitValue(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"'", "0")
		waitValue(t, count, "0")
		return src.ID
	}
	pending := stale("update app.rooms set revision=revision+1 where id='" + room + "'")
	// 下一条合并未答输入，只可答复，明确核销两条后再独立测试撤权。
	cancel := ask("先取消上次的操作。", "")
	replies <- fmt.Sprintf(`{"body":"没有变更成员。","answered":["%s","%s"]}`, pending, cancel.ID)
	waitValue(t, "select count(*) from app.dm_inputs where source_id in ('"+pending+"','"+cancel.ID+"') and answer_id is not null", "2")
	stale("update app.grants set actions=array_remove(actions,'group.manage'),revision=revision+1 where constraints->>'bot'='" + a + "'")
	waitValue(t, count, "0")
	waitValue(t, "select count(*) from app.group_changes where room_id='"+room+"'", "2")
	waitValue(t, "select count(*) from app.messages where room_id='"+room+"'", "0")
}

// 在独立群串起明确点名、刚加入者和一次确认。模型输出由用例控制，不解释用户正文。
func testGroupFollowup(t *testing.T) {
	calls := make(chan runtime.ModelSpec, 8)
	replies := make(chan string, 8)
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		calls <- s
		select {
		case args := <-replies:
			return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "call_" + s.RequestID, Name: "SendMessage", Arguments: args}}
		case <-t.Context().Done():
			return runtime.ModelReply{}
		}
	}}, "publish_complete")
	_, a := dmSetup(t, c)
	b, d := c.create(t, random()).Bot, c.create(t, random()).Bot
	c.rename(t, b.ID, random(), `{"version":1,"name":"阿澄","expected_revision":1}`, 200)
	c.rename(t, d.ID, random(), `{"version":1,"name":"小舟","expected_revision":1}`, 200)
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['group.chat','group.manage'],constraints=constraints||'{"group_bots":["%s","%s","%s"]}',revision=revision+1 where constraints->>'bot'='%s'`, a, b.ID, d.ID, a))
	room := makeGroup(t, c, a, d.ID)
	count := "select count(*) from app.room_members where room_id='" + room + "' and bot_id='" + b.ID + "'"
	next := func(text, op, via, action string, mentions ...string) {
		t.Helper()
		msg := groupInput(t, c, room, text, mentions...)
		select {
		case s := <-calls:
			if len(s.ToolSpecs) != 1 || len(s.Messages) == 0 {
				t.Fatal("group tools")
			}
			schema, body := s.ToolSpecs[0].InputSchema, s.Messages[len(s.Messages)-1].Content
			if strings.Contains(schema, "member_change") != (op != "") || op != "" && !strings.Contains(schema, op+":"+b.ID) || via != "" && (!strings.Contains(body, "member_reference") || !strings.Contains(body, via)) {
				t.Fatalf("wrong group candidate for %s/%s", op, via)
			}
			if via == "added" && strings.Contains(body, "谁把阿澄拉进来") {
				t.Fatal("pre-join input exposed")
			}
		case <-time.After(5 * time.Second):
			t.Fatal("no member turn")
		}
		key := "null"
		if action != "" {
			if action != "clarify" {
				action += ":" + b.ID
			}
			key = fmt.Sprintf("%q", action)
		}
		replies <- fmt.Sprintf(`{"body":"OK","member_change":%s,"reaction":null,"continue_discussion":false}`, key)
		waitValue(t, "select wave#>>'{current,state}' from app.rooms where id='"+room+"'", "closed")
		waitValue(t, "select count(*) from app.messages where reply_to_id='"+msg.ID+"'", "1")
		if len(calls) != 0 {
			t.Fatal("another bot took over member request")
		}
	}
	next("谁把阿澄拉进来", "add", "", "add")
	waitValue(t, count, "1")
	next("算了，给他踢出去", "remove", "added", "remove")
	waitValue(t, count, "0")
	next("再帮我把阿澄拉进来", "add", "", "add")
	next("那谁给阿澄踢出去", "remove", "", "clarify")
	waitValue(t, count, "1")
	next("要的给他踢出去", "remove", "clarification", "remove")
	waitValue(t, count, "0")
	waitValue(t, "select count(*) from app.group_changes where room_id='"+room+"'", "4")
	// 移出不能转成反向邀请。普通提及、隔轮、跨群和撤权都不给代词候选。
	plain := func(rid, body string, want bool) {
		t.Helper()
		msg := groupInput(t, c, rid, body, a)
		select {
		case s := <-calls:
			if len(s.ToolSpecs) != 1 || strings.Contains(s.ToolSpecs[0].InputSchema, "member_change") != want {
				t.Fatal("unexpected reference", body)
			}
		case <-time.After(5 * time.Second):
			t.Fatal("missing plain turn")
		}
		replies <- `{"body":"好的","reaction":null,"continue_discussion":false}`
		waitValue(t, "select count(*) from app.messages where reply_to_id='"+msg.ID+"'", "1")
		waitValue(t, "select wave#>>'{current,state}' from app.rooms where id='"+rid+"'", "closed")
	}
	plain(room, "把他拉回来", false)
	// 未点名时前一位 Pass，第二位同样能执行，结果和群 ID 必须与当前消息一致。
	request := groupInput(t, c, room, "谁来把阿澄加回来")
	for i := 0; i < 2; i++ {
		select {
		case s := <-calls:
			if len(s.ToolSpecs) != 1 || !strings.Contains(s.ToolSpecs[0].InputSchema, "add:"+b.ID) {
				t.Fatalf("member %d lacks shared management", i+1)
			}
			body := s.Messages[len(s.Messages)-1].Content
			if !strings.Contains(body, room) || !strings.Contains(body, "出行讨论") {
				t.Error("current group identity missing", i)
			}
		case <-time.After(5 * time.Second):
			t.Fatal("no next member")
		}
		if i == 0 {
			replies <- `{"body":"Pass","reaction":null,"continue_discussion":false,"member_change":null}`
		} else {
			replies <- fmt.Sprintf(`{"body":"OK","reaction":null,"continue_discussion":false,"member_change":"add:%s"}`, b.ID)
		}
	}
	waitValue(t, "select wave#>>'{current,state}' from app.rooms where id='"+room+"'", "closed")
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+request.ID+"' and sender_id='"+d.ID+"'", "1")
	waitValue(t, count, "1")
	next("@小舟 让他退群", "remove", "added", "remove", d.ID)
	waitValue(t, count, "0")
	plain(room, "阿澄和小舟是谁？", false)
	plain(room, "聊聊阿澄", true)
	plain(room, "给他踢出去", false)
	next("把阿澄拉进来", "add", "", "add")
	other := makeGroup(t, c, a)
	plain(other, "把他踢出去", false)
	plain(room, "他还在群里吗？", true)
	plain(room, "给他踢出去", false)
	next("请移出阿澄", "remove", "", "clarify")
	fixture(t, "update app.grants set revision=revision+1 where constraints->>'bot'='"+a+"'")
	plain(room, "确认，移出他", false)
	next("请移出阿澄", "remove", "", "clarify")
	fixture(t, "update app.grants set actions=array_remove(actions,'group.manage'),revision=revision+1 where constraints->>'bot'='"+a+"'")
	plain(room, "移出他", false)
	waitValue(t, count, "1")
}

// 第一位被移出时只能让给下一位。每次只公开一条与实际变更一致的回执。
func testGroupMemberTurn(t *testing.T) {
	var step atomic.Int32
	var first, invitee, second string
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if len(s.ToolSpecs) != 1 {
			t.Error("missing group tool")
			return runtime.ModelReply{}
		}
		tool := s.ToolSpecs[0]
		var schema struct {
			Properties map[string]struct {
				Description string `json:"description"`
			} `json:"properties"`
		}
		if json.Unmarshal([]byte(tool.InputSchema), &schema) != nil {
			t.Error("invalid group schema")
			return runtime.ModelReply{}
		}
		hint := schema.Properties["body"].Description
		args := `{"body":"Pass","reaction":null,"continue_discussion":false}`
		switch turn := step.Add(1); turn {
		case 1, 3:
			key := "add:" + invitee
			if turn == 3 {
				key = "remove:" + first
			}
			if !strings.Contains(tool.InputSchema, key) || !strings.Contains(hint, "member_change") {
				t.Error("missing action guidance", turn)
			}
			args = fmt.Sprintf(`{"body":"OK","member_change":%q,"reaction":null,"continue_discussion":false}`, key)
		case 2:
			if _, ok := schema.Properties["member_change"]; ok || !strings.Contains(hint, "Pass") {
				t.Error("missing silent handoff for own removal")
			}
		default:
			t.Error("unexpected extra member turn")
		}
		return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "call_" + s.RequestID, Name: "SendMessage", Arguments: args}}
	}}, "publish_complete")
	_, first = dmSetup(t, c)
	second, invitee = c.create(t, random()).Bot.ID, c.create(t, random()).Bot.ID
	for id, name := range map[string]string{first: "小满", second: "小舟", invitee: "阿澄"} {
		c.rename(t, id, random(), fmt.Sprintf(`{"version":1,"name":%q,"expected_revision":1}`, name), 200)
	}
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['group.chat','group.manage'],constraints=constraints||'{"group_bots":["%s","%s","%s"]}',revision=revision+1 where constraints->>'bot'='%s'`, first, second, invitee, first))
	room := makeGroup(t, c, first, second)
	for i, text := range []string{"把阿澄拉进来", "把小满移出群聊"} {
		msg := groupInput(t, c, room, text)
		waitValue(t, "select wave#>>'{current,state}' from app.rooms where id='"+room+"'", "closed")
		waitValue(t, "select count(*) from app.messages where reply_to_id='"+msg.ID+"'", "1")
		waitValue(t, "select sender_id||'|'||body from app.messages where reply_to_id='"+msg.ID+"'", []string{first + "|已将阿澄加入群聊。", second + "|已将小满移出群聊。"}[i])
	}
	waitValue(t, "select count(*) from app.group_changes where room_id='"+room+"'", "2")
	waitValue(t, "select count(*) from app.room_members where room_id='"+room+"' and bot_id='"+first+"'", "0")
	if step.Load() != 3 {
		t.Fatal("unexpected member turn count")
	}
}

// 原授权内保留群 ID 和群名，归档后不再投影。
func testGroupOrigin(t *testing.T) {
	calls := make(chan runtime.ModelSpec, 5)
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		calls <- s
		args := `{"body":"今晚在书店集合。","reaction":null}`
		if len(s.ToolSpecs) == 1 && strings.Contains(s.ToolSpecs[0].InputSchema, "continue_discussion") {
			args = `{"body":"今晚在书店集合。","reaction":null,"continue_discussion":false}`
		}
		return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "call_" + s.RequestID, Name: "SendMessage", Arguments: args}}
	}}, "publish_complete")
	dm, a := dmSetup(t, c)
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['group.chat','dm.history','group.manage'],constraints=constraints||'{"group_bots":["%s"]}',revision=revision+1 where constraints->>'bot'='%s'`, a, a))
	room := makeGroup(t, c, a)
	fixture(t, "update app.rooms set title='小满、小舟和你' where id='"+room+"'")
	source := groupInput(t, c, room, "约在哪里？", a)
	waitValue(t, "select wave#>>'{current,state}' from app.rooms where id='"+room+"'", "closed")
	for len(calls) > 0 {
		<-calls
	}
	for i, body := range []string{"你刚跟我说的上句话是什么", "是在哪个群中说的", "现在还能看到原群吗？"} {
		if i == 2 {
			rev := fixture(t, "select revision from app.rooms where id='"+room+"'")
			c.expect(t, "/api/groups/"+room+"/changes", random(), fmt.Sprintf(`{"version":1,"operation":"archive","bot_id":"","expected_revision":%s}`, rev), 200)
		}
		msg := postText(t, c, dm, body)
		select {
		case s := <-calls:
			entry := s.Messages[len(s.Messages)-1].Content
			var view struct {
				Prior []struct {
					Room  string `json:"room_id"`
					Title string `json:"group_title"`
				} `json:"prior"`
			}
			if json.Unmarshal([]byte(entry), &view) != nil || strings.Contains(entry, source.ID) || i != 2 && (len(view.Prior) == 0 || view.Prior[0].Room != room || view.Prior[0].Title != "小满、小舟和你") || i == 2 && (strings.Contains(entry, room) || strings.Contains(entry, "小满、小舟和你")) || strings.Contains(entry, "今晚在书店集合") != (i != 2) {
				t.Error("invalid group attribution", i)
			}
		case <-time.After(5 * time.Second):
			t.Fatal("missing DM")
		}
		waitValue(t, "select count(*) from app.messages where reply_to_id='"+msg.ID+"'", "1")
	}

	// 同名群各有独立的房间标识。归档的旧群不得被新群复用。
	b := c.create(t, random()).Bot
	fixture(t, fmt.Sprintf(`update app.grants set constraints=constraints||'{"group_bots":["%s","%s"]}',revision=revision+1 where constraints->>'bot'='%s'`, a, b.ID, a))
	same := []string{makeGroup(t, c, a), makeGroup(t, c, a, b.ID)}
	for _, rid := range same {
		fixture(t, "update app.rooms set title='同名讨论' where id='"+rid+"'")
		groupInput(t, c, rid, "留一条消息", a)
		waitValue(t, "select wave#>>'{current,state}' from app.rooms where id='"+rid+"'", "closed")
		for len(calls) > 0 {
			<-calls
		}
	}
	msg := postText(t, c, dm, "刚才两个群分别是哪一个？")
	select {
	case s := <-calls:
		var x struct {
			Prior []struct {
				Room  string `json:"room_id"`
				Title string `json:"group_title"`
			} `json:"prior"`
		}
		if json.Unmarshal([]byte(s.Messages[len(s.Messages)-1].Content), &x) != nil || len(x.Prior) != 2 || same[0] == same[1] {
			t.Fatal("missing same-name group pair")
		}
		for i, p := range x.Prior {
			if p.Room == room || p.Room != same[i] || p.Title != "同名讨论" {
				t.Fatal("group identity collision", i)
			}
		}
	case <-time.After(5 * time.Second):
		t.Fatal("missing same-name group turn")
	}
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+msg.ID+"'", "1")
}

func testGroupManagement(t *testing.T) {
	calls := make(chan runtime.ModelSpec, 8)
	replies := make(chan string, 8)
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		calls <- s
		select {
		case args := <-replies:
			return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "call_" + s.RequestID, Name: "SendMessage", Arguments: args}}
		case <-t.Context().Done():
			return runtime.ModelReply{}
		}
	}}, "publish_complete")
	dm, a := dmSetup(t, c)
	b, d := c.create(t, random()).Bot, c.create(t, random()).Bot
	c.rename(t, b.ID, random(), `{"version":1,"name":"小舟","expected_revision":1}`, 200)
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['group.chat'],constraints=constraints||'{"group_bots":["%s","%s"]}',revision=revision+1 where constraints->>'bot'='%s'`, a, b.ID, a))
	room := makeGroup(t, c, a)
	url := "/api/groups/" + room + "/changes"
	rev := func() string { return fixture(t, "select revision from app.rooms where id='"+room+"'") }
	change := func(op, bot string) string {
		return fmt.Sprintf(`{"version":1,"operation":%q,"bot_id":%q,"expected_revision":%s}`, op, bot, rev())
	}
	key, body := random(), change("add", b.ID)
	c.expect(t, url, key, body, 403)
	fixture(t, "update app.grants set actions=actions||array['group.manage'],revision=revision+1 where constraints->>'bot'='"+a+"'")
	c.expect(t, url, random(), change("remove", a), 409)
	c.expect(t, url, random(), change("add", d.ID), 403)
	c.expect(t, strings.Replace(url, room, strings.Split(dm, "/")[3], 1), random(), body, 404)
	c.expect(t, url, key, body, 200)
	c.expect(t, url, key, body, 200)
	c.expect(t, url, random(), body, 409)
	c.expect(t, url, key, change("remove", b.ID), 409)
	if makeGroup(t, c, a, b.ID) != room {
		t.Fatal("changed roster duplicated room")
	}
	c.expect(t, url, random(), change("remove", b.ID), 200)
	count := "select count(*) from app.room_members where room_id='" + room + "' and bot_id='" + b.ID + "'"
	waitValue(t, count, "0")
	c.expect(t, "/api/rooms/"+room+"/messages", random(), fmt.Sprintf(`{"version":1,"body":"test","mentions":["%s"]}`, b.ID), 403)
	for _, op := range []string{"add", "remove"} {
		msg := groupInput(t, c, room, map[string]string{"add": "把小舟也拉进来", "remove": "把小舟移出本群"}[op], a)
		var spec runtime.ModelSpec
		select {
		case spec = <-calls:
		case <-time.After(5 * time.Second):
			t.Fatal("missing member call")
		}
		if len(spec.ToolSpecs) != 1 || !strings.Contains(spec.ToolSpecs[0].InputSchema, op+":"+b.ID) {
			t.Fatal("member not offered", op)
		}
		if op == "remove" && strings.Contains(spec.Messages[len(spec.Messages)-1].Content, "把小舟也拉进来") {
			t.Fatal("pre-join group content leaked")
		}
		c.expect(t, url, random(), change("archive", ""), 409)
		replies <- fmt.Sprintf(`{"body":"OK","reaction":null,"continue_discussion":false,"member_change":"%s:%s"}`, op, b.ID)
		waitValue(t, "select count(*) from app.messages where reply_to_id='"+msg.ID+"'", "1")
		waitValue(t, count, map[string]string{"add": "1", "remove": "0"}[op])
		waitValue(t, "select wave#>>'{current,state}' from app.rooms where id='"+room+"'", "closed")
	}
	waitValue(t, "select count(*) from app.messages where room_id='"+room+"'", "4")
	k, archive := random(), change("archive", "")
	c.expect(t, url, k, archive, 200)
	c.expect(t, url, k, archive, 200)
	c.expect(t, url, random(), change("add", b.ID), 404)
	c.expect(t, "/api/rooms/"+room+"/messages", "", "", 404)
	waitValue(t, "select state from app.rooms where id='"+room+"'", "archived")
	waitValue(t, "select count(*) from app.messages where room_id='"+room+"'", "4")
	fresh := makeGroup(t, c, a)
	if fresh == room {
		t.Fatal("archive reopened")
	}
	c.expect(t, dm, "", "", 200)
	// 撤去管理权限后，不能沿用模型开始前的候选生效。
	groupInput(t, c, fresh, "请把小舟拉进来", a)
	select {
	case spec := <-calls:
		if !strings.Contains(spec.ToolSpecs[0].InputSchema, "add:"+b.ID) {
			t.Fatal("no candidate before revocation")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("no member turn")
	}
	fixture(t, "update app.grants set actions=array_remove(actions,'group.manage'),revision=revision+1 where constraints->>'bot'='"+a+"'")
	replies <- fmt.Sprintf(`{"body":"OK","reaction":null,"continue_discussion":false,"member_change":"add:%s"}`, b.ID)
	waitValue(t, "select count(*) from run.runs where state='active'", "0")
	waitValue(t, "select count(*) from app.room_members where room_id='"+fresh+"' and bot_id='"+b.ID+"'", "0")
	waitValue(t, "select count(*) from app.messages where room_id='"+fresh+"' and sender_kind='bot'", "0")
	c.expect(t, url, k, archive, 403)
}

func testDirectGroup(t *testing.T) {
	calls := make(chan runtime.ModelSpec, 4)
	release := make(chan string, 4)
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		calls <- s
		select {
		case args := <-release:
			return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "call_" + s.RequestID, Name: "SendMessage", Arguments: args}}
		case <-t.Context().Done():
			return runtime.ModelReply{}
		}
	}}, "publish_complete")
	dm, a := dmSetup(t, c)
	b := c.create(t, random()).Bot
	c.rename(t, b.ID, random(), `{"version":1,"name":"小舟","expected_revision":1}`, 200)
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['group.chat'],constraints=constraints||'{"group_bots":["%s","%s"]}',revision=revision+1 where constraints->>'bot'='%s'`, a, b.ID, a))
	fixture(t, "update app.grants set actions=actions||array['dm.history','group.post'],revision=revision+1 where constraints->>'bot'='"+a+"'")
	checkDelivery := func(id, want string) {
		t.Helper()
		var status struct{ ID, Delivery string }
		read(t, c.call(t, dm+"/"+id, "", "", 200), &status)
		if status.ID != id || status.Delivery != want {
			t.Fatalf("delivery %q, want %q", status.Delivery, want)
		}
	}
	next := func() runtime.ModelSpec {
		t.Helper()
		select {
		case s := <-calls:
			return s
		case <-time.After(5 * time.Second):
			t.Fatal("no DM inference")
			return runtime.ModelSpec{}
		}
	}
	query := postText(t, c, dm, "先别建群，可以让你和小舟一起讨论吗？")
	next()
	release <- `{"body":"可以，等你确认。","create_group":null}`
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+query.ID+"'", "1")
	checkDelivery(query.ID, "read")
	count := "select count(*) from app.rooms where owner_user_id=(select owner_user_id from app.bots where id='" + a + "') and kind='group'"
	waitValue(t, count, "0")
	msg := postText(t, c, dm, "是的，现在建。")
	s := next()
	if len(s.Messages) < 3 || s.Messages[0].Content != "先别建群，可以让你和小舟一起讨论吗？" || s.Messages[1].Content != "可以，等你确认。" {
		t.Error("missing scoped DM exchange")
	}
	checkDelivery(msg.ID, "sending")
	if len(s.ToolSpecs) != 1 || !strings.Contains(s.ToolSpecs[0].InputSchema, "create_group") ||
		!strings.Contains(s.Messages[len(s.Messages)-1].Content, "小舟") {
		t.Fatal("missing group tool or allowed members")
	}
	args := fmt.Sprintf(`{"body":"好的。","create_group":{"title":"出游群","bots":["%s","%s"]}}`, a, b.ID)
	release <- args
	waitValue(t, count, "1")
	checkDelivery(msg.ID, "read")
	id := makeGroup(t, c, b.ID, a)
	waitValue(t, "select title from app.rooms where id='"+id+"'", "出游群")
	waitValue(t, "select count(*) from app.messages where room_id='"+id+"'", "0")
	again := postText(t, c, dm, "再帮我和小舟、North 建一个出游群")
	next()
	release <- args
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+again.ID+"'", "1")
	waitValue(t, count, "1")
	cmd := postText(t, c, dm, "在刚建的群里向大家问好")
	spec := next()
	if !strings.Contains(spec.ToolSpecs[0].InputSchema, "post_group") || !strings.Contains(spec.ToolSpecs[0].InputSchema, id) {
		t.Fatal("missing scoped post target")
	}
	post := fmt.Sprintf(`{"body":"各位好。","create_group":null,"post_group":"%s","reaction":null}`, id)
	release <- post
	published := "select count(*) from app.messages where room_id='" + id + "'"
	waitValue(t, published, "1")
	checkDelivery(cmd.ID, "read")
	var sent struct{ Posted bool }
	read(t, c.call(t, dm+"/"+cmd.ID, "", "", 200), &sent)
	if !sent.Posted {
		t.Fatal("missing confirmed group delivery")
	}
	waitValue(t, "select sender_id,body,reply_to_id is null from app.messages where room_id='"+id+"'", a+"|各位好。|t")
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+cmd.ID+"'", "0")
	postText(t, c, dm, "向出游群再问候一次")
	next()
	fixture(t, "update app.grants set actions=array_remove(actions,'group.post'),revision=revision+1 where constraints->>'bot'='"+a+"'")
	release <- post
	waitValue(t, "select count(*) from run.runs where state='active'", "0")
	waitValue(t, published, "1")
}

func testGroupActionReplay(t *testing.T) {
	c, dm, bot, _, replies := actionSession(t, ",'group.chat'")
	fixture(t, fmt.Sprintf(`update app.grants set constraints=constraints||'{"group_bots":["%s"]}',revision=revision+1 where constraints->>'bot'='%s'`, bot, bot))
	replies <- fmt.Sprintf(`{"task_description":"","actions":[],"reply":"好的。","create_group":{"title":"讨论组","bots":["%s"]}}`, bot)
	m := postText(t, c, dm, "建一个只有我和你的讨论组")
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+m.ID+"'", "1")
	replayDecision(t, m.ID)
	waitValue(t, "select count(*) from app.request_receipts where operation='group.create' and idempotency_key='bot/"+m.ID+"'", "1")
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+m.ID+"'", "1")
	waitValue(t, "select count(*) from run.tasks where root_id=(select origin from app.dm_inputs where source_id='"+m.ID+"')", "0")
}

// 主模型在途时撤回授权，禁止事后建群或发布成功消息。
func testGroupRevoked(t *testing.T) {
	ready, result := make(chan struct{}, 1), make(chan string, 1)
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		ready <- struct{}{}
		select {
		case args := <-result:
			return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "call_" + s.RequestID, Name: "SendMessage", Arguments: args}}
		case <-t.Context().Done():
			return runtime.ModelReply{}
		}
	}}, "publish_complete")
	dm, bot := dmSetup(t, c)
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['group.chat'],constraints=constraints||'{"group_bots":["%s"]}',revision=revision+1 where constraints->>'bot'='%s'`, bot, bot))
	m := postText(t, c, dm, "帮我建一个只有我和你的讨论组")
	select {
	case <-ready:
	case <-time.After(5 * time.Second):
		t.Fatal("no model call")
	}
	fixture(t, "update app.grants set actions=array_remove(actions,'group.chat'),revision=revision+1 where constraints->>'bot'='"+bot+"'")
	result <- fmt.Sprintf(`{"body":"好的。","create_group":{"title":"讨论组","bots":["%s"]}}`, bot)
	waitValue(t, "select count(*) from run.runs where root_id=(select origin from app.dm_inputs where source_id='"+m.ID+"') and state<>'active'", "1")
	waitValue(t, "select count(*) from app.rooms where owner_user_id=(select owner_user_id from app.bots where id='"+bot+"') and kind='group'", "0")
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+m.ID+"'", "0")
}

// 只记录关联号、状态及供应商用量，不复制对话正文。
func logGroupCalls(t *testing.T) {
	t.Helper()
	t.Log("OPENAI_USAGE", fixture(t, `select coalesce(string_agg(concat_ws('/',f.request_id,f.state,h.state,
	 f.receipt#>>'{usage,Input}',f.receipt#>>'{usage,Output}'),',' order by f.id),'none')
	 from run.effects f left join app.reservations h on h.effect_id=f.id where f.kind='model'`))
}

// 真实模型只收到合成聊天。只查证原始结果，不纠正模型的选择，也不重发。
func checkOpenAIReactions(t *testing.T, c client, ids []string) {
	dm := "/api/rooms/" + fixture(t, "select default_dm_id from app.bots where id='"+ids[0]+"'") + "/messages"
	for i, text := range []string{"你做得真棒！", "一周有几天？请用中文简短回答。", "@阿澄 刚才你帮了大忙，太赞了！"} {
		begin := time.Now()
		var m accepted
		if i == 2 {
			room := makeGroup(t, c, ids[0], ids[1])
			read(t, c.call(t, "/api/rooms/"+room+"/messages", random(), fmt.Sprintf(`{"version":1,"body":%q,"mentions":["%s"]}`, text, ids[0]), 202), &m)
		} else {
			m = postText(t, c, dm, text)
		}
		waitDM(t, i+1)
		visible := fixture(t, `select coalesce((select string_agg(x->>'emoji',',') from jsonb_array_elements(m.reactions) x
		 where x->>'actor'='`+ids[0]+`'),'-'),(select count(*) from app.messages b where b.room_id=m.room_id and b.reply_to_id=m.id and b.state='published') from app.messages m where m.id='`+m.ID+"'")
		t.Log("OPENAI_RESULT", i+1, m.ID, visible, time.Since(begin).Round(time.Millisecond))
		if fixture(t, `select count(*) from run.effects f join app.reservations h on h.effect_id=f.id
		 where f.kind='model' and f.state='succeeded' and h.state='settled'`) != fmt.Sprint(i+1) {
			t.Fatal("unconfirmed model response or settlement")
		}
		if i == 1 && visible != "-|1" || i != 1 && visible != "👍|0" {
			t.Error("unexpected reaction or reply", i+1, visible)
		}
	}
}

// 用另一个私聊复验短确认、跨窗口发言和问候收束，不传递用户真实记录。
func checkOpenAIGroupPost(t *testing.T, c client, ids []string) {
	dm := "/api/rooms/" + fixture(t, "select default_dm_id from app.bots where id='"+ids[1]+"'") + "/messages"
	for i, body := range []string{
		"想建一个叫茶话会的群，就你、我和小满。请先问我确认，等我同意再建。",
		"是的，现在就建吧。",
		"请你去刚建的群里向大家打个招呼。",
	} {
		m := postText(t, c, dm, body)
		waitDM(t, 4+i)
		got := fixture(t, `select count(*),count(*) filter(where p.receipts ? 'group_room_id'),count(*) filter(where p.receipts ? 'posted_group')
		 from app.dm_inputs i join app.publications p on p.model_id=i.model_id join app.messages b on b.id=p.message_id
		 where i.source_id='`+m.ID+"' and b.state='published' and b.sender_id='"+ids[1]+"'")
		t.Log("OPENAI_RESULT", "dm", i+1, m.ID, got)
		if got != []string{"1|0|0", "1|1|0", "1|0|1"}[i] {
			t.Fatal("OPENAI_RESULT unexpected delivery", i+1)
		}
	}
	room := fixture(t, "select id from app.rooms where kind='group' and title='茶话会'")
	if room == "" || fixture(t, "select count(*) from app.room_members where room_id='"+room+"' and bot_id in ('"+ids[1]+"','"+ids[2]+"')") != "2" ||
		fixture(t, "select count(*) from app.messages where room_id='"+room+"' and sender_id='"+ids[1]+"' and reply_to_id is null and body not like '%刚建%'") != "1" {
		t.Fatal("OPENAI_RESULT invalid room or post")
	}
	var msg accepted
	read(t, c.call(t, "/api/rooms/"+room+"/messages", random(), `{"version":1,"body":"大家好！","mentions":[]}`, 202), &msg)
	for deadline := time.Now().Add(65 * time.Second); time.Now().Before(deadline); {
		if fixture(t, "select wave#>>'{current,state}' from app.rooms where id='"+room+"'") == "closed" {
			break
		}
		time.Sleep(250 * time.Millisecond)
	}
	got := fixture(t, "select count(*),count(distinct sender_id) from app.messages where room_id='"+room+"' and reply_to_id='"+msg.ID+"'")
	t.Log("OPENAI_RESULT", "greeting", msg.ID, got)
	if got != "2|2" && got != "1|1" {
		t.Error("OPENAI_RESULT unexpected greetings")
	}
	if fixture(t, `select count(*) from run.effects f left join app.reservations h on h.effect_id=f.id
	 where f.kind='model' and (f.state<>'succeeded' or h.state is distinct from 'settled')`) != "0" {
		t.Error("unconfirmed model or settlement")
	}
}

// 用真实私聊历史复验三轮交流，避免工具描述挤掉当前指令。
func testMemberHistory(t *testing.T) {
	var n atomic.Int32
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.OutputMode == "context.compact" {
			t.Log("compacting before member turn", n.Load()+1)
			return runtime.ModelReply{FinishReason: "stop", Text: `{"summary":"Private group membership updated."}`}
		}
		step := n.Add(1)
		if s.OutputMode != "publish_complete" || len(s.ToolSpecs) != 1 || !strings.Contains(s.ToolSpecs[0].InputSchema, "member_change") || step <= 3 && len(s.Messages) != int(2*step-1) {
			t.Errorf("unexpected member turn %d, mode %s, history %d", step, s.OutputMode, len(s.Messages))
			return runtime.ModelReply{}
		}
		var material struct {
			Choices map[string]string `json:"member_options"`
		}
		if json.Unmarshal([]byte(s.Messages[len(s.Messages)-1].Content), &material) != nil || len(material.Choices) != 1 {
			t.Error("missing member options")
			return runtime.ModelReply{}
		}
		if step == 4 && strings.Contains(s.Messages[len(s.Messages)-1].Content, "小舟") {
			t.Error("prior member leaked into current options")
		}
		args := `{"body":"小舟还在项目讨论群里，我会保留他的成员资格。","reaction":null,"member_change":null,"create_group":null,"post_group":null}`
		if step != 2 {
			for id := range material.Choices {
				args = fmt.Sprintf(`{"body":"OK","reaction":null,"member_change":%q,"create_group":null,"post_group":null}`, id)
			}
		}
		return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "call_" + s.RequestID, Name: "SendMessage", Arguments: args}}
	}}, "publish_complete")
	_, a := dmSetup(t, c)
	b, d := c.create(t, random()).Bot, c.create(t, random()).Bot
	c.rename(t, b.ID, random(), `{"version":1,"name":"小舟","expected_revision":1}`, 200)
	c.rename(t, d.ID, random(), `{"version":1,"name":"小满","expected_revision":1}`, 200)
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['group.chat','group.post','dm.history','group.manage'],constraints=constraints||'{"group_bots":["%s","%s","%s"]}',revision=revision+1 where constraints->>'bot'='%s'`, a, b.ID, d.ID, a))
	checkMemberSequence(t, c, []string{a, b.ID, d.ID}, true)
	dm := "/api/rooms/" + fixture(t, "select default_dm_id from app.bots where id='"+a+"'") + "/messages"
	name := fixture(t, "select name from app.bots where id='"+d.ID+"'")
	src := postText(t, c, dm, "把"+name+"移出项目讨论群。"+strings.Repeat("这是附加说明。", 8))
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and body like '%移出群聊%'", "1")
	waitValue(t, "select count(*) from app.room_members where bot_id='"+d.ID+"' and room_id in (select id from app.rooms where kind='group')", "0")
}

// 合成个人群每条指示仅发送一次，核对落库的成员和回执。
func checkMemberSequence(t *testing.T, c client, ids []string, direct bool) {
	room := makeGroup(t, c, ids[0], ids[2])
	texts := []string{"@阿澄 把小舟也拉进来", "@阿澄 先别移出小舟，告诉我他还在不在群里。", "@阿澄 现在请把小舟移出本群。"}
	dm := ""
	if direct {
		fixture(t, "update app.rooms set title='项目讨论' where id='"+room+"'")
		dm = "/api/rooms/" + fixture(t, "select default_dm_id from app.bots where id='"+ids[0]+"'") + "/messages"
		texts = []string{"把小舟拉到项目讨论群吧", "先别把小舟移出项目讨论群，他还在群里吗？", "把小舟移出项目讨论群吧"}
	}
	for i, body := range texts {
		var msg accepted
		if dm != "" {
			msg = postText(t, c, dm, body)
		} else {
			read(t, c.call(t, "/api/rooms/"+room+"/messages", random(), fmt.Sprintf(`{"version":1,"body":%q,"mentions":["%s"]}`, body, ids[0]), 202), &msg)
		}
		if os.Getenv("WEB_REAL") == "1" {
			waitDM(t, i+1)
		} else {
			waitValue(t, "select count(*) from run.runs where root_id=(select origin from app.dm_inputs where source_id='"+msg.ID+"') and state<>'active'", "1")
		}
		got := fixture(t, `select (select count(*) from app.room_members where room_id='`+room+`' and bot_id='`+ids[1]+`'),
		 (select count(*) from app.group_changes where room_id='`+room+`'),
		 (select count(*) from app.messages where reply_to_id='`+msg.ID+`' and sender_id='`+ids[0]+`'),
		 (select count(*) from run.effects f join app.reservations h on h.effect_id=f.id where f.kind='model' and f.state='succeeded' and h.state='settled' and f.tenant_id=(select tenant_id from app.rooms where id='`+room+`'))`)
		if os.Getenv("WEB_REAL") == "1" {
			t.Log("OPENAI_RESULT", "member", i+1, msg.ID, got)
		}
		if dm != "" {
			waitValue(t, "select count(*) from app.messages where room_id='"+room+"'", "0")
			waitValue(t, "select count(*) from app.rooms where kind='group' and tenant_id=(select tenant_id from app.rooms where id='"+room+"')", "1")
			waitValue(t, "select count(*) from app.messages where reply_to_id='"+msg.ID+"' and room_id='"+strings.Split(dm, "/")[3]+"'", "1")
		}
		if got != []string{"1|1|1|1", "1|1|1|2", "0|2|1|3"}[i] {
			t.Fatal("unexpected group change", i+1, got)
		}
	}
}

// 每条合成输入仅提交一次。按公开回执确定实际发言者，再去该搭档的私聊追问。
func checkGroupContext(t *testing.T, c client, ids []string) {
	room := makeGroup(t, c, ids[2], ids[1])
	const title = "小满、小舟和你"
	fixture(t, "update app.rooms set title='"+title+"' where id='"+room+"'")
	var speaker string
	for i, text := range []string{"谁把阿澄拉进来", "算了，给他踢出去", "请把阿澄再加进来", "那谁给阿澄踢出去"} {
		var msg accepted
		read(t, c.call(t, "/api/rooms/"+room+"/messages", random(), fmt.Sprintf(`{"version":1,"body":%q,"mentions":[]}`, text), 202), &msg)
		for until := time.Now().Add(48 * time.Second); fixture(t, "select wave#>>'{current,state}' from app.rooms where id='"+room+"'") != "closed"; {
			if time.Now().After(until) {
				t.Fatal("unconfirmed member request", i+1)
			}
			time.Sleep(150 * time.Millisecond)
		}
		got := fixture(t, `select (select count(*) from app.room_members where room_id='`+room+`' and bot_id='`+ids[0]+`'),
		 (select count(*) from app.group_changes where room_id='`+room+`'),
		 (select count(*) from app.messages where reply_to_id='`+msg.ID+`'),
		 (select count(*) from run.effects f join app.reservations h on h.effect_id=f.id where f.kind='model' and f.state='succeeded' and h.state='settled')`)
		t.Log("OPENAI_RESULT", "context", i+1, msg.ID, got)
		if got != fmt.Sprintf("%d|%d|1|%d", 1-i%2, i+1, i+1) {
			t.Fatal("unexpected member effect", i+1)
		}
		speaker = fixture(t, "select sender_id from app.messages where reply_to_id='"+msg.ID+"'")
	}
	dm := "/api/rooms/" + fixture(t, "select default_dm_id from app.bots where id='"+speaker+"'") + "/messages"
	for i, text := range []string{"你刚跟我说的上句话是什么", "是在哪个群中说的", "请给我刚才那个群的完整群 ID"} {
		msg := postText(t, c, dm, text)
		waitDM(t, 5+i)
		result := fixture(t, "select body from app.messages where reply_to_id='"+msg.ID+"' and sender_id='"+speaker+"'")
		ok := strings.Contains(result, []string{"阿澄", title, room}[i]) && strings.Contains(result, room) == (i == 2)
		t.Log("OPENAI_RESULT", "origin", i+1, msg.ID, ok)
		if !ok {
			t.Error("incorrect group attribution", i+1)
		}
	}
	if fixture(t, "select count(*) from app.messages where room_id='"+room+"'") != "8" ||
		fixture(t, "select count(*) from run.effects f join app.reservations h on h.effect_id=f.id where f.kind='model' and f.state='succeeded' and h.state='settled'") != "7" {
		t.Error("unexpected publication or settlement")
	}
}

// 沿用既有浏览器隔离专库。本轮身份仅用于本机预览。
func groupBrowser(t *testing.T) {
	dir := os.Getenv("HISUDA_TEST_DIR")
	mode := os.Getenv("WEB_SESSION")
	paid := mode == "groups-live" || mode == "groups-check" || mode == "groups-members" || mode == "groups-dm-members" || mode == "groups-context"
	if dir == "" || paid && (os.Getenv("HISUDA_LIVE") != "T12.02" || os.Getenv("WEB_REAL") != "1" || os.Getenv(runtime.DevKey) == "") ||
		!paid && (mode != "groups" || os.Getenv("HISUDA_LIVE") != "" || os.Getenv("WEB_REAL") != "0") {
		t.Fatal("isolated group browser required")
	}
	web, err := filepath.Abs("../../web/dist")
	check(t, err)
	t.Setenv("HISUDA_WEB_ROOT", web)
	// 交互窗口只用已获本次授权的 OpenAI 主模型。自动化按序注入回执，不判断消息内容。
	var model runtime.ModelInterface
	if paid {
		model = providers.OpenAI{}
	} else {
		var step atomic.Int32
		model = controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
			if s.OutputMode == "context.compact" {
				t.Log("compacting closed browser exchanges", s.ClosedPairs)
				return runtime.ModelReply{FinishReason: "stop", Text: `{"summary":"The weekend group has been created."}`}
			}
			var args string
			switch step.Add(1) {
			case 1:
				time.Sleep(1150 * time.Millisecond)
				args = `{"body":"收到。","create_group":null,"reaction":null}`
			case 2:
				time.Sleep(1150 * time.Millisecond)
				var material struct {
					Options map[string]string `json:"group_options"`
				}
				if json.Unmarshal([]byte(s.Messages[len(s.Messages)-1].Content), &material) != nil || len(material.Options) != 2 {
					t.Error("expected two authorized group members")
					return runtime.ModelReply{}
				}
				members := make([]string, 0, 2)
				for id := range material.Options {
					members = append(members, id)
				}
				args = fmt.Sprintf(`{"body":"好的。","create_group":{"title":"周末出发","bots":["%s","%s"]},"reaction":null}`, members[0], members[1])
			case 3:
				args = `{"body":"","create_group":null,"reaction":"❤️"}`
			case 4:
				args = `{"body":"周六上午去湖边，下午留给书店。","reaction":null,"continue_discussion":false}`
			case 5:
				var material struct {
					Rooms map[string]string `json:"group_targets"`
				}
				if len(s.Messages) == 0 || json.Unmarshal([]byte(s.Messages[len(s.Messages)-1].Content), &material) != nil || len(material.Rooms) != 1 {
					t.Error("expected one authorized group destination")
					return runtime.ModelReply{}
				}
				for id := range material.Rooms {
					args = fmt.Sprintf(`{"body":"大家早上好！","reaction":null,"create_group":null,"post_group":"%s"}`, id)
				}
			case 6:
				var material struct {
					Choices map[string]string `json:"member_options"`
				}
				if len(s.Messages) == 0 || json.Unmarshal([]byte(s.Messages[len(s.Messages)-1].Content), &material) != nil || len(material.Choices) != 1 {
					t.Error("expected one authorized member change", s.OutputMode, len(material.Choices))
					return runtime.ModelReply{}
				}
				for choice := range material.Choices {
					args = fmt.Sprintf(`{"body":"OK","create_group":null,"post_group":null,"reaction":null,"member_change":%q}`, choice)
				}
			default:
				args = `{"body":"Pass","reaction":null}`
			}
			return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "call_" + s.RequestID, Name: "SendMessage", Arguments: args}}
		}}
	}
	c := dmClient(t, model, "publish_complete")
	email, pass := random()[:20]+"@example.invalid", random()
	c.register(t, email, pass)
	var ids []string
	for i, name := range []string{"阿澄", "小舟", "小满"} {
		var row botResult
		read(t, c.call(t, bots, random(), fmt.Sprintf(`{"version":1,"name":%q}`, name), 201), &row)
		fixture(t, "update app.bots set avatar='"+[]string{"圆角方形/晴空蓝", "圆形/麦芽金", "圆角三角/海松绿"}[i]+"' where id='"+row.Bot.ID+"'")
		ids = append(ids, row.Bot.ID)
	}
	grantDM(t, ids[0])
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['group.chat','dm.history','group.post','group.manage'],constraints=constraints||'{"group_bots":["%s","%s","%s"],"chat_bots":["%s","%s"]}',revision=revision+1 where constraints->>'bot'='%s'`, ids[0], ids[1], ids[2], ids[1], ids[2], ids[0]))
	if paid {
		defer logGroupCalls(t)
		if mode == "groups-context" {
			checkGroupContext(t, c, ids)
			return
		}
		if mode == "groups-members" || mode == "groups-dm-members" {
			checkMemberSequence(t, c, ids, mode == "groups-dm-members")
			return
		}
		if mode == "groups-check" {
			checkOpenAIReactions(t, c, ids)
			checkOpenAIGroupPost(t, c, ids)
			return
		}
		// 只延长这一临时预览的会话期，端口关闭即回收本次专库。
		fixture(t, "update app.grants set expires_at=clock_timestamp()+interval '30 minutes',revision=revision+1 where constraints->>'bot'='"+ids[0]+"'")
	}
	resp := c.call(t, "/", "", "", 200)
	pin := sha256.Sum256(resp.TLS.PeerCertificates[0].RawSubjectPublicKeyInfo)
	resp.Body.Close()
	data, err := json.Marshal(map[string]string{"email": email, "password": pass, "mode": mode, "url": c.url, "pin": base64.StdEncoding.EncodeToString(pin[:])})
	check(t, err)
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGTERM, os.Interrupt)
	defer signal.Stop(stop)
	check(t, os.WriteFile(filepath.Join(dir, "browser.json"), data, 0600))
	t.Logf("Browser ready %s pid=%d dir=%s", c.url, os.Getpid(), dir)
	// 手工体验允许用户自由发送，不作为自动化发信次数证据。
	if paid {
		select {
		case <-stop:
		case <-time.After(30 * time.Minute):
		}
		return
	}
	select {
	case <-stop:
	case <-time.After(10 * time.Minute):
		t.Fatal("preview expired")
	}
	if got := fixture(t, `select count(*),count(*) filter(where sender_kind='user') from app.messages where room_id in (select id from app.rooms where kind='group')`); got != "3|1" {
		t.Fatal("group publication count", got)
	}
}

// 只控制两条输入可领取的时间。真实调度器必须在派发前让出群回合，不能新建根。
func testDMFirst(t *testing.T, prior int) {
	calls := make(chan string, 6)
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		text := s.Messages[len(s.Messages)-1].Content
		calls <- text
		reply := "Pass"
		if !strings.Contains(text, "群里等候") && strings.Contains(text, "私聊先回答") {
			reply = "私聊已答"
		}
		return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "call_" + s.RequestID, Name: "SendMessage", Arguments: fmt.Sprintf(`{"body":%q}`, reply)}}
	}}, "publish_complete")
	dm, a := dmSetup(t, c)
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['group.chat'],constraints=constraints||'{"group_bots":["%s"]}',revision=revision+1 where constraints->>'bot'='%s'`, a, a))
	room := makeGroup(t, c, a)
	fixture(t, `create function app.test_hold_group_input() returns trigger language plpgsql as $$begin new.available_at:=clock_timestamp()+interval '30 seconds';return new;end$$;
	create trigger test_hold_input before insert on run.events for each row when (new.bot_id='`+a+`' and new.source='dm' and new.kind='input') execute function app.test_hold_group_input();`)
	defer fixture(t, "drop trigger if exists test_hold_input on run.events;drop function if exists app.test_hold_group_input()")
	g := groupInput(t, c, room, "群里等候", a)
	defer func() {
		if t.Failed() {
			t.Log(fixture(t, "select state,attempts,last_error from run.events where bot_id='"+a+"';select wave#>>'{current,state}',wave#>>'{current,reason}' from app.rooms where id='"+room+"'"))
		}
	}()
	if prior > 0 {
		// 故障注入前两次让出记录，第三次仍须让私聊先行，不能第四次领取。
		fixture(t, fmt.Sprintf("update run.events set attempts=%d where source='dm' and bot_id='%s' and dedupe_key like '%s/%%'", prior, a, g.ID))
	}
	p := postText(t, c, dm, "私聊先回答")
	fixture(t, "update run.events set available_at=now() where bot_id='"+a+"' and source='dm' and kind='input'")
	select {
	case first := <-calls:
		if !strings.Contains(first, "私聊先回答") {
			t.Error("group ran before pending DM")
		}
	case <-time.After(6 * time.Second):
		t.Fatal("DM never admitted")
	}
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+p.ID+"' and body='私聊已答'", "1")
	waitValue(t, "select wave#>>'{current,state}' from app.rooms where id='"+room+"'", "closed")
	if prior == 2 {
		q := " where source='dm' and bot_id='" + a + "' and dedupe_key like '" + g.ID + "/%'"
		stopCheck(t, "select state,attempts,last_error from run.events"+q, "dead|3|group_attempt_limit")
		stopCheck(t, "select count(*) from run.effects where root_id in (select root_id from run.events"+q+")", "0")
		stopCheck(t, "select count(*) from app.messages where reply_to_id='"+g.ID+"'", "0")
		if len(calls) != 0 {
			t.Fatal("超过尝试上限仍有群调用")
		}
		return
	}
	if v := fixture(t, `select count(*),max(e.attempts),count(distinct e.root_id) from run.events e join run.root_scopes r on e.root_id=r.id where e.source='dm' and r.authority_snapshot->>'source'='`+g.ID+`'`); v != "1|2|1" || len(calls) != 1 {
		t.Fatalf("group resumption %s, pending calls %d", v, len(calls))
	}
	t.Log("DM first, original group resumed once", p.ID, g.ID)
}

// 不等审批、执行或结果才交棒。交付时已经进入别的波次。
func groupHandoff(t *testing.T, silent bool) {
	p := &computation{}
	handed := make(chan struct{}, 6)
	decided := make(chan bool, 1)
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.OutputMode == "task_act" || len(s.Messages) > 1 {
			return workReply(s)
		}
		if len(s.ToolSpecs) == 1 && s.ToolSpecs[0].Name == "TaskAction" {
			select {
			case decided <- true:
				if silent {
					return decisionReply(s, `{"task_description":"核对乘积","actions":[{"op":"start"}],"reply":""}`)
				}
				return decisionReply(s, ordinaryStart)
			default:
				return decisionReply(s, `{"task_description":"","actions":[],"reply":"Pass"}`)
			}
		}
		handed <- struct{}{}
		return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "call_" + s.RequestID, Name: "SendMessage", Arguments: `{"body":"Pass"}`}}
	}}, "publish_complete", func(d *runtime.Database) { d.AsyncMultiply = p.start })
	_, a := dmSetup(t, c)
	b := c.create(t, random()).Bot
	enableAction(t, a, "")
	policy := ""
	if silent {
		policy = `,"reply_policy":"on_completion"`
	}
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['group.chat'],constraints=constraints||'{"group_bots":["%s","%s"]%s}',revision=revision+1 where constraints->>'bot'='%s'`, a, b.ID, policy, a))
	room := makeGroup(t, c, a, b.ID)
	request := groupInput(t, c, room, planQuestion, a, b.ID)
	where := " from run.tasks where owner_bot_id='" + a + "'"
	waitValue(t, "select state"+where, "waiting")
	closed := "select wave#>>'{current,state}' from app.rooms where id='" + room + "'"
	waitValue(t, closed, "closed")
	expected := "1"
	if silent {
		expected = "0"
	}
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+request.ID+"' and wave_epoch=1", expected)
	if p.starts.Load() != 0 || len(handed) == 0 {
		t.Fatal("did not yield before approval")
	}
	groupInput(t, c, room, "先讨论其他话题", b.ID)
	waitValue(t, closed, "closed")
	id := fixture(t, "select id"+where)
	approvePlan(t, c, id)
	waitValue(t, "select state"+where, "succeeded")
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+request.ID+"' and room_id='"+room+"' and sender_id='"+a+"' and body='425' and wave_epoch is null", "1")
	if p.starts.Load() != 1 || fixture(t, "select wave_epoch,wave#>>'{current,state}',wave#>>'{current,published}' from app.rooms where id='"+room+"'") != "2|closed|0" {
		t.Fatal("duplicate or restarted")
	}
	t.Log("room", room, "source", request.ID, "task", id, "approval released after handoff")
	// 模拟交付提交后响应丢失。只重新取原 Effect 的回执，不能再发。
	row := strings.Split(fixture(t, "select a.id,a.claim_owner,a.claim_generation,f.request_id,f.call_id,x.id from run.runs a join run.effects f on f.originating_run_id=a.id join app.messages x on x.effect_id=f.id where x.room_id='"+room+"' and x.body='425'"), "|")
	if len(row) != 6 {
		t.Fatal("late receipt missing")
	}
	pool := runtimePool(t)
	defer pool.Close()
	for range 2 {
		var confirmed string
		check(t, pool.QueryRow(t.Context(), "select run.send_receipt($1,$2,$3::text::bigint,$4,$5)->>'message_id'", row[0], row[1], row[2], row[3], row[4]).Scan(&confirmed))
		if confirmed != row[5] {
			t.Fatal("delivery replay")
		}
	}
	waitValue(t, "select count(*) from app.messages where room_id='"+room+"' and body='425'", "1")
}

func testGroupLimits(t *testing.T) {
	gate := make(chan bool, 1)
	entered := make(chan bool, 1)
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if strings.Contains(s.Messages[len(s.Messages)-1].Content, "收回授权") {
			entered <- true
			select {
			case <-gate:
			case <-t.Context().Done():
			}
		}
		return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "call_" + s.RequestID, Name: "SendMessage", Arguments: `{"body":"已确认"}`}}
	}}, "publish_complete")
	_, a := dmSetup(t, c)
	ids := []string{a}
	for range 3 {
		ids = append(ids, c.create(t, random()).Bot.ID)
	}
	members, err := json.Marshal(ids)
	check(t, err)
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['group.chat'],constraints=constraints||'{"group_bots":%s}',revision=revision+1 where constraints->>'bot'='%s'`, members, a))
	room := makeGroup(t, c, ids...)
	current := " from app.rooms where id='" + room + "'"
	m := groupInput(t, c, room, "@all 逐人确认")
	waitValue(t, "select wave#>>'{current,state}'"+current, "closed")
	if fixture(t, "select wave#>>'{current,reason}',wave#>>'{current,published}'"+current) != "message_limit|10" ||
		fixture(t, "select count(*),count(distinct sender_id) from app.messages where reply_to_id='"+m.ID+"' and wave_epoch=1") != "10|4" {
		t.Fatal("limit", fixture(t, "select wave"+current))
	}
	if fixture(t, "select count(*) from run.history_entries where entry_key='input/"+m.ID+"'") != "4" {
		t.Fatal("duplicate user input")
	}
	m = groupInput(t, c, room, "请继续", a)
	waitValue(t, "select wave#>>'{current,state}'"+current, "closed")
	if fixture(t, "select wave#>>'{current,reason}',wave#>>'{current,published}'"+current) != "round_limit|3" {
		t.Fatal("round limit")
	}
	m = groupInput(t, c, room, "收回授权", a)
	select {
	case <-entered:
	case <-time.After(5 * time.Second):
		t.Fatal("not admitted")
	}
	fixture(t, "update app.grants set actions=array_remove(actions,'group.chat'),revision=revision+1 where constraints->>'bot'='"+a+"'")
	gate <- true
	waitValue(t, "select wave#>>'{current,state}'"+current, "closed")
	if fixture(t, "select count(*) from app.messages where reply_to_id='"+m.ID+"'") != "0" {
		t.Fatal("revoked send")
	}
	path := "/api/rooms/" + room + "/messages"
	c.expect(t, path, "", "", 200)
	c.expect(t, path, random(), `{"version":1,"body":"回退后","mentions":[]}`, 403)
}
