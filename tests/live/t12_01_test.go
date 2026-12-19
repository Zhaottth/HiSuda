package live

import (
	"fmt"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

func changeBot(t *testing.T, c client, bot, action string, rev int, key string, status int) botResult {
	t.Helper()
	body := fmt.Sprintf(`{"version":1,"action":%q,"expected_revision":%d}`, action, rev)
	var result botResult
	read(t, c.call(t, bots+"/"+bot+"/lifecycle", key, body, status), &result)
	return result
}
func TestT1201(t *testing.T) {
	t.Run("lifecycle", func(t *testing.T) {
		c := customer(t)
		c.register(t, random()[:18]+"@example.invalid", random())
		a := c.create(t, random()).Bot
		query := func(sql string) string { return fixture(t, sql+" where id='"+a.ID+"'") }
		main := query("select main_session_id from app.bots")
		changeBot(t, c, a.ID, "delete", 1, random(), 403)
		fixture(t, "update app.grants set actions=actions||array['bot.manage'], revision=revision+1 where tenant_id=(select tenant_id from app.bots where id='"+a.ID+"')")
		other := separate(t, c)
		other.register(t, random()[:16]+"@example.invalid", random())
		ob := other.create(t, random()).Bot
		changeBot(t, c, ob.ID, "delete", 1, random(), 404)
		key := random()
		b := changeBot(t, c, a.ID, "clone", 1, key, 200).Bot
		if b.ID == a.ID || b.DM == a.DM || b.ID == "" || changeBot(t, c, a.ID, "clone", 1, key, 200).Bot != b {
			t.Fatal("clone replay")
		}
		c.create(t, random())
		c.create(t, random())
		c.expect(t, bots, random(), create, 409)
		if fixture(t, "select count(distinct main_session_id),count(distinct default_dm_id) from app.bots where owner_user_id=(select owner_user_id from app.bots where id='"+a.ID+"')") != "4|4" {
			t.Fatal("main identity")
		}
		request := func(id string, rev int) *http.Request {
			target := "null"
			if id != "" {
				target = fmt.Sprintf("%q", id)
			}
			req, e := http.NewRequest("PATCH", c.url+"/api/account", strings.NewReader(fmt.Sprintf(`{"version":1,"expected_revision":%d,"primary_bot_id":%s}`, rev, target)))
			check(t, e)
			req.Header.Set("Idempotency-Key", random())
			req.Header.Set("Content-Type", "application/json")
			req.Header.Set("Origin", c.url)
			return req
		}
		status := func(r *http.Request) int {
			res, e := c.Do(r)
			if e != nil {
				return 0
			}
			defer res.Body.Close()
			return res.StatusCode
		}
		results := make(chan int, 2)
		for _, id := range []string{a.ID, b.ID} {
			req := request(id, 1)
			go func() { results <- status(req) }()
		}
		first, second := <-results, <-results
		if first+second != 609 || first != 200 && second != 200 {
			t.Fatalf("CAS %d/%d", first, second)
		}
		if status(request("", 2)) != 200 || status(request(a.ID, 3)) != 200 {
			t.Fatal("explicit clear or choose")
		}
		primary := func() string {
			var p struct {
				ID string `json:"primary_bot_id"`
			}
			read(t, c.call(t, "/api/account", "", "", 200), &p)
			return p.ID
		}
		if status(request(ob.ID, 4)) != 404 {
			t.Fatal("foreign primary")
		}
		fixture(t, "update app.room_members set joined_seq=joined_seq+1 where bot_id='"+b.ID+"'")
		if status(request(b.ID, 4)) != 404 {
			t.Fatal("invalid DM")
		}
		for i, op := range []string{"pin", "mute", "hide", "show", "pause", "resume", "archive", "restore", "delete"} {
			key := random()
			changeBot(t, c, a.ID, op, i+1, key, 200)
			if i < 2 && primary() != a.ID || i >= 2 && primary() != "" {
				t.Fatal("preference side effect", op)
			}
			if op == "hide" && status(request(a.ID, 5)) != 404 {
				t.Fatal("hidden primary")
			}
			if op == "delete" {
				changeBot(t, c, a.ID, op, i+1, key, 200)
			}
		}
		changeBot(t, c, a.ID, "restore", 10, random(), 404)
		c.expect(t, bots+"/"+a.ID, "", "", 404)
		if query("select main_session_id from app.bots") != main || fixture(t, "select count(*) from app.boxes") != "0" {
			t.Fatal("identity changed")
		}
	})
	t.Run("concurrent_dm", func(t *testing.T) {
		in := make(chan runtime.ModelSpec, 4)
		release := make(chan struct{})
		c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
			in <- s
			select {
			case <-release:
			case <-t.Context().Done():
			}
			return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "call_bot", Name: "SendMessage", Arguments: `{"body":"ok"}`}}
		}}, "publish_complete")
		closed := false
		defer func() {
			if !closed {
				close(release)
			}
		}()
		path, a := dmSetup(t, c)
		b := c.create(t, random()).Bot
		fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['bot.manage'],constraints=constraints||'{"chat_bots":["%s"]}',revision=revision+1 where constraints->>'bot'='%s'`, b.ID, a))
		accept(t, c, path)
		// 只给测试租户两个并发名额。默认单槽不得由 Bot 设置绕过。
		fixture(t, "update run.dispatch_scopes set admission_limit=2 where consumer='runtime' and tenant_id=(select tenant_id from app.bots where id='"+a+"')")
		next := func() runtime.ModelSpec {
			select {
			case s := <-in:
				return s
			case <-time.After(4 * time.Second):
				t.Fatal("blocked")
				return runtime.ModelSpec{}
			}
		}
		next()
		msg := accept(t, c, "/api/rooms/"+b.DM+"/messages")
		next()
		changeBot(t, c, a, "delete", 1, random(), 200)
		close(release)
		closed = true
		waitValue(t, "select count(*) from app.messages where reply_to_id='"+msg.ID+"'", "1")
		waitValue(t, "select count(*) from run.runs where state<>'active' and tenant_id=(select tenant_id from app.bots where id='"+a+"')", "2")
		if fixture(t, "select count(*) from app.messages where sender_kind='bot' and sender_id='"+a+"'") != "0" {
			t.Fatal("late publication")
		}
		c.expect(t, path, random(), question, 403)
		changeBot(t, c, b.ID, "archive", 1, random(), 200)
		c.expect(t, "/api/rooms/"+b.DM+"/messages", random(), question, 403)
		var history struct{ Messages []struct{ Body string } }
		read(t, c.call(t, "/api/rooms/"+b.DM+"/messages", "", "", 200), &history)
		if len(history.Messages) != 2 || history.Messages[1].Body != "ok" {
			t.Fatal("archive lost history")
		}
	})
	t.Run("restart", func(t *testing.T) {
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
		b := c.create(t, random()).Bot
		main := fixture(t, "select main_session_id from app.bots where id='"+b.ID+"'")
		c.rename(t, b.ID, random(), `{"version":1,"name":"East","expected_revision":1}`, 200)
		fixture(t, "update app.grants set actions=actions||array['bot.manage','bot.probe'],revision=revision+1 where tenant_id=(select tenant_id from app.bots where id='"+b.ID+"');"+saturate)
		op := c.probe(t, b.ID, random())
		changeBot(t, c, b.ID, "delete", 2, random(), 409)
		stop()
		d, stop := start()
		d.Jar = c.Jar
		d.wait(t, op, "prepared")
		d.expect(t, op.URL+"/cancel", random(), version, 200)
		fixture(t, freeSlots)
		key := random()
		changeBot(t, d, b.ID, "delete", 2, key, 200)
		stop()
		e, _ := start()
		e.Jar = c.Jar
		changeBot(t, e, b.ID, "delete", 2, key, 200)
		var list struct{ Bots []any }
		read(t, e.call(t, bots, "", "", 200), &list)
		if len(list.Bots) != 0 || fixture(t, "select count(*) from app.bots where owner_user_id=(select owner_user_id from app.bots where id='"+b.ID+"')") != "1" {
			t.Fatal("resurrected bot")
		}
		if fixture(t, "select b.state,b.config_version,s.config_version,s.id from app.bots b join run.sessions s on s.id=b.main_session_id where b.id='"+b.ID+"'") != "deleted|3|3|"+main {
			t.Fatal("identity or config fence")
		}
		if fixture(t, "select state from run.effects where id='"+op.ID+"'") != "cancelled" {
			t.Fatal("effect replay")
		}
	})
}
