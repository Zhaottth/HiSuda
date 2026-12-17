package live

import (
	"fmt"
	"net/http"
	"os"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
)

func historyAccess(t *testing.T, bot string, on bool) {
	actions := "array_remove(actions,'dm.history')"
	if on {
		actions = "actions||array['dm.history']"
	}
	fixture(t, "update app.grants set revision=revision+1,actions="+actions+" where constraints->>'bot'='"+bot+"'")
}

func TestT1301(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	live := os.Getenv("HISUDA_LIVE") == "T13.01"
	var model runtime.ModelInterface = controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.OutputMode == "context.compact" {
			return runtime.ModelReply{FinishReason: "stop", Text: `{"summary":"Synthetic bilingual exchanges. Answer 42."}`}
		}
		return workReply(s)
	}}
	if live {
		model = providers.OpenAI{}
	}
	c := dmClient(t, model, "publish_complete")
	path, bot := dmSetup(t, c)
	historyAccess(t, bot, true)
	scope := " and session_id=(select main_session_id from app.bots where id='" + bot + "')"
	start := time.Now()
	defer func() {
		t.Log(time.Since(start), fixture(t, `select f.id,f.request_id,f.receipt->>'provider',f.args_ref#>>'{spec,OutputMode}',jsonb_array_length(f.args_ref#>'{spec,Messages}'),h.state,h.consumed_amount,f.receipt#>>'{usage,Input}',f.receipt#>>'{usage,Output}',f.receipt#>>'{usage,CacheKnown}',f.receipt#>>'{usage,CachedInput}' from run.effects f join app.reservations h on h.effect_id=f.id where true`+scope+` order by f.created_at`))
	}()
	for i := 1; i <= 4; i++ {
		if i == 4 {
			historyAccess(t, bot, false)
		}
		m := postText(t, c, path, fmt.Sprintf("Sample %d. %s Call SendMessage once with only 42 as body.", i, strings.Repeat("蓝天 blue. ", 61)))
		for until := time.Now().Add(49 * time.Second); fixture(t, "select count(*) from run.runs where state<>'active'"+scope) != fmt.Sprint(i); {
			if !time.Now().Before(until) {
				t.Fatal("missing completed run", i)
			}
			time.Sleep(100 * time.Millisecond)
		}
		if fixture(t, "select count(*) from app.messages where reply_to_id='"+m.ID+"' and body='42'") != "1" {
			t.Fatal("missing answer", i, fixture(t, "select state,phase from run.runs"))
		}
	}
	if got := fixture(t, `select string_agg(jsonb_array_length(args_ref#>'{spec,Messages}')::text,',' order by created_at) from run.effects where args_ref#>>'{spec,OutputMode}'='publish_complete'`+scope); got != "1,3,2,1" {
		t.Fatal("source material", got)
	}
	if fixture(t, "select count(*) from app.reservations where state='settled' and tenant_id=(select tenant_id from app.bots where id='"+bot+"')") != "5" || fixture(t, "select count(*) from run.history_entries where entry_kind in ('tool_call','tool_result')"+scope) != "8" || fixture(t, "select count(*) from run.sessions where frozen_prefix->>'version'='1' and bot_id='"+bot+"'") != "1" {
		t.Fatal("metering or archive")
	}
	if fixture(t, "select count(*) from app.messages where body like 'Sample %' and room_id=(select default_dm_id from app.bots where id='"+bot+"')") != "4" {
		t.Fatal("lost original")
	}
}

func TestWindowReentry(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires dedicated PG")
	}
	const old = "Write to /old in Chinese, include the checked product and its factors."
	const change = "改用英文，写到 /new，保留算式与结果。"
	const goal = workQuestion + " " + old
	p := &computation{}
	var resumed = make(chan string, 1)
	model := controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.OutputMode == "context.compact" {
			return runtime.ModelReply{FinishReason: "stop", Text: `{"summary":"discussion"}`}
		}
		if s.OutputMode == "task_plan" {
			return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{Name: "UpdateTaskPlan", ID: "plan_" + s.RequestID, Arguments: planJSON}}
		}
		r := workReply(s)
		if s.OutputMode == "task_act" {
			return r
		}
		if s.Messages[0].Content == goal {
			resumed <- s.Messages[1].Content
			r.Call.Arguments = `{"body":"17 x 25 = 425"}`
		} else if s.Messages[len(s.Messages)-2].Content == change {
			r.Call.Arguments = `{"amend":true,"body":"ok"}`
		} else {
			r.Call.Arguments = `{"amend":false,"body":"ok"}`
		}
		return r
	}}
	email, pass := random()[:24]+"@example.invalid", random()
	var path, bot, accountKey string
	t.Run("before_restart", func(t *testing.T) {
		c := dmClient(t, model, "publish_complete", func(d *runtime.Database) { d.AsyncMultiply = p.start })
		accountKey = os.Getenv(runtime.DevKey)
		c.register(t, email, pass)
		b := c.create(t, random()).Bot
		bot = b.ID
		path = "/api/rooms/" + b.DM + "/messages"
		grantDM(t, bot)
		allowWork(t, bot, goal)
		fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['dm.history','task.approve','task.plan'],constraints=constraints||'{"approval_seconds":120,"proofs":{"source":{"kind":"input","title":"核对原始算式"},"compute":{"kind":"tool","title":"计算并核对乘积"},"send":{"kind":"delivery","title":"发送计算结果","updated_title":"按新要求发送结果"},"extra":{"kind":"check","title":"补充检查"}}}',revision=revision+1 where constraints->>'bot'='%s'`, bot))
		postText(t, c, path, goal)
		waitValue(t, "select wait_spec->>'reason' from run.tasks", "approval")
		for i := 0; i <= 200; i++ {
			text := fmt.Sprintf("noise %d %s", i, strings.Repeat("今日天气不错。", 5))
			if i == 98 {
				text = change
			}
			m := postText(t, c, path, text)
			waitValue(t, "select count(*) from app.messages where reply_to_id='"+m.ID+"'", "1")
		}
	})
	if t.Failed() {
		return
	}
	version := fixture(t, "select frozen_prefix->>'version' from run.sessions where bot_id='"+bot+"'")
	t.Log("closed sections", version)
	if version == "" || version == "1" || fixture(t, "select count(*) from run.history_entries where entry_kind='user_input'") != "202" {
		t.Fatal("insufficient archive")
	}
	c := dmClient(t, model, "publish_complete", func(d *runtime.Database) { t.Setenv(runtime.DevKey, accountKey); d.AsyncMultiply = p.start })
	// Fresh login after relaunch.
	c.expect(t, password, random(), c.form(t, email, pass, "login"), 200)
	aid := fixture(t, "select wait_spec->>'approval' from run.tasks")
	c.expect(t, "/api/approvals/"+aid+"/decision", random(), `{"version":1,"expected_revision":1,"decision":"approve"}`, 200)
	waitValue(t, "select state from run.tasks", "succeeded")
	select {
	case msg := <-resumed:
		if !strings.Contains(msg, change) || strings.Contains(msg, "noise") || p.starts.Load() != 1 {
			t.Fatal("wrong requirements")
		}
	default:
		t.Fatal("missing recovery")
	}
	if fixture(t, "select checkpoint->>'constraint_revision' from run.tasks") != "2" {
		t.Fatal("lost task change")
	}
}

func TestWindowRevoked(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires dedicated PG")
	}
	entered, release := make(chan struct{}), make(chan struct{})
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.OutputMode == "context.compact" {
			close(entered)
			select {
			case <-release:
			case <-t.Context().Done():
			}
			return runtime.ModelReply{FinishReason: "stop", Text: `{"summary":"late"}`}
		}
		return workReply(s)
	}}, "publish_complete")
	path, bot := dmSetup(t, c)
	historyAccess(t, bot, true)
	for i := 1; i <= 3; i++ {
		postText(t, c, path, strings.Repeat("蓝天 blue. ", 65))
		if i < 3 {
			waitDM(t, i)
		}
	}
	select {
	case <-entered:
	case <-time.After(4 * time.Second):
		t.Fatal("missing compaction")
	}
	fixture(t, "update app.messages set message_revision=message_revision+1 where seq=1")
	close(release)
	waitDM(t, 3)
	if fixture(t, "select count(*) from run.sessions where frozen_prefix is not null") != "0" || fixture(t, "select count(*) from app.messages where sender_kind='bot'") != "2" {
		t.Fatal("stale summary installed or published")
	}
}

func TestWindowShortPairs(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires dedicated PG")
	}
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.OutputMode == "context.compact" {
			return runtime.ModelReply{FinishReason: "stop", Text: `{"summary":"42"}`}
		}
		return workReply(s)
	}}, "publish_complete")
	path, bot := dmSetup(t, c)
	historyAccess(t, bot, true)
	for i := 1; i <= 18; i++ {
		m := postText(t, c, path, "x")
		waitValue(t, "select count(*) from app.messages where reply_to_id='"+m.ID+"'", "1")
	}
	if fixture(t, "select count(*) from run.sessions where frozen_prefix->>'version'='1'") != "1" ||
		fixture(t, "select count(*) from app.messages where body='x'") != "18" {
		t.Fatal("lost short exchange or failed to archive at projection bound")
	}
}

type searchPage struct {
	Cursor    string
	Through   int64
	Watermark int64 `json:"room_watermark"`
	Messages  []struct{ Body string }
}

func TestHistorySearch(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires dedicated PG")
	}
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.OutputMode == "context.compact" {
			return runtime.ModelReply{FinishReason: "stop", Text: `{"summary":"internal-only"}`}
		}
		return workReply(s)
	}}, "publish_complete")
	path, bot := dmSetup(t, c)
	historyAccess(t, bot, true)
	for i := range 34 {
		m := postText(t, c, path, fmt.Sprintf("蓝天 %d %%_", i))
		waitValue(t, "select count(*) from app.messages where reply_to_id='"+m.ID+"'", "1")
	}
	waitValue(t, "select count(*) from run.runs where session_id=(select main_session_id from app.bots where id='"+bot+"') and state='succeeded'", "34")
	count := fixture(t, "select count(*) from run.effects")
	if fixture(t, "select count(*) from run.sessions where bot_id='"+bot+"' and frozen_prefix->>'text'='internal-only'") != "1" {
		t.Fatal("missing private summary")
	}
	path += "/search"
	search := func(term string, page searchPage, status int) searchPage {
		t.Helper()
		req, e := http.NewRequest("POST", c.url+path, strings.NewReader(fmt.Sprintf(`{"version":1,"term":%q}`, term)))
		check(t, e)
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Origin", c.url)
		req.Header.Set("Idempotency-Key", random())
		if page.Cursor != "" {
			req.Header.Set("Snapshot-Cursor", page.Cursor)
			req.Header.Set("After-Seq", strconv.FormatInt(page.Through, 10))
		}
		r, e := c.Do(req)
		check(t, e)
		defer r.Body.Close()
		if r.StatusCode != status {
			t.Fatalf("search %d want %d", r.StatusCode, status)
		}
		var result searchPage
		if status == 200 {
			read(t, r, &result)
		}
		return result
	}
	first := search("蓝天", searchPage{}, 200)
	if len(first.Messages) != 32 || first.Through != 64 || first.Watermark != 68 || first.Cursor == "" {
		t.Fatal("first page")
	}
	second := search("%_", first, 200)
	if len(second.Messages) != 2 || second.Through != 68 || second.Messages[1].Body != "蓝天 33 %_" {
		t.Fatal("next page")
	}
	none := search("internal-only", searchPage{}, 200)
	if len(none.Messages) != 0 || none.Through != 64 || len(search("internal-only", none, 200).Messages) != 0 {
		t.Fatal("private data exposed")
	}
	search(" ", searchPage{}, 422)
	stale := first
	stale.Cursor += "x"
	search("蓝天", stale, 410)
	other := separate(t, c)
	other.register(t, random()[:24]+"@example.invalid", random())
	other.expect(t, path, random(), `{"version":1,"term":"蓝天"}`, 404)
	historyAccess(t, bot, false)
	search("蓝天", first, 410)
	fixture(t, "update app.grants set actions=array_remove(actions,'bot.read'),revision=revision+1 where constraints->>'bot'='"+bot+"'")
	search("蓝天", searchPage{}, 403)
	if fixture(t, "select count(*) from run.effects") != count {
		t.Fatal("search dispatched work")
	}
}
