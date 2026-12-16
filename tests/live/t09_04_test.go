package live

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

func grantPrediction(t *testing.T, bot string) {
	t.Helper()
	fixture(t, fmt.Sprintf(`UPDATE app.grants SET actions=actions||ARRAY['composer.predict'],
 constraints=constraints||'{"prediction_policy":"composer-v1","prediction_budget":100000}',revision=revision+1
 WHERE constraints->>'bot'='%s';
 INSERT INTO run.dispatch_scopes(tenant_id,consumer,admission_limit)
 SELECT tenant_id,'runtime',2 FROM app.bots WHERE id='%s'
 ON CONFLICT (tenant_id,consumer) DO UPDATE SET admission_limit=2`, bot, bot))
}

type predictionResult struct {
	State, Reason, Suggestion string
	ID                        string `json:"prediction_id"`
	URL                       string `json:"status_url"`
	Version                   int
	Enabled                   bool `json:"composer_prediction_enabled"`
}

func editorNonce() string {
	s := random()
	return s[:8] + "-" + s[8:12] + "-" + s[12:16] + "-" + s[16:20] + "-" + s[20:32]
}
func editorRequest(c client, method, path, key, body, nonce string) (int, predictionResult, error) {
	var result predictionResult
	req, e := http.NewRequest(method, c.url+path, strings.NewReader(body))
	if e != nil {
		return 0, result, e
	}
	req.Header.Set("Origin", c.url)
	if key != "" {
		req.Header.Set("Idempotency-Key", key)
	}
	if nonce != "" {
		req.Header.Set("Editor-Nonce", nonce)
	}
	if body != "" {
		req.Header.Set("Content-Type", "application/json")
	}
	res, e := c.Do(req)
	if e != nil {
		return 0, result, e
	}
	defer res.Body.Close()
	if !strings.Contains(res.Header.Get("Cache-Control"), "no-store") {
		return res.StatusCode, result, fmt.Errorf("private response cacheable")
	}
	return res.StatusCode, result, json.NewDecoder(res.Body).Decode(&result)
}

// Simulate a lost upstream reply without changing the production transport,
// clock, model slot limits, or settlement path.
type predictionFaults struct {
	runtime.ModelInterface
	lose *atomic.Bool
}

func (m predictionFaults) Complete(ctx context.Context, req *runtime.ModelRequest) (runtime.ModelReply, error) {
	reply, err := m.ModelInterface.Complete(ctx, req)
	if !m.lose.Load() {
		return reply, err
	}
	<-ctx.Done()
	return runtime.ModelReply{RequestID: reply.RequestID}, ctx.Err()
}

func TestT0904(t *testing.T) {
	if os.Getenv("WEB_SESSION") != "" {
		if os.Getenv("WEB_SESSION") != "prediction" && os.Getenv("WEB_SESSION") != "prediction-live" {
			t.Fatal("invalid browser mode")
		}
		TestWebSession(t)
		return
	}
	if os.Getenv("HISUDA_LIVE") != "" {
		t.Fatal("real deployment requires the isolated browser driver")
	}
	var count atomic.Int32
	var lose atomic.Bool
	slow := make(chan struct{}, 2)
	model := frameProvider{ModelInterface: controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.Purpose != "composer_prediction" || len(s.ToolSpecs) != 0 || s.OutputLimit != 128 || len(s.Messages) > 7 ||
			s.Messages[len(s.Messages)-2].Role != "user" || s.Messages[len(s.Messages)-1].Role != "assistant" ||
			strings.Contains(fmt.Sprint(s.Messages), "private protocol") {
			t.Error("untrusted prediction context")
		}
		count.Add(1)
		body := `{"suggestion":"那下午去哪里比较好？"}`
		switch s.Messages[len(s.Messages)-2].Content {
		case "没有追问":
			body = `{"suggestion":null}`
		case "多字段":
			body = `{"suggestion":"how?","x":1}`
		case "慢回复", "在途关停":
			slow <- struct{}{}
			time.Sleep(400 * time.Millisecond)
		}
		return runtime.ModelReply{FinishReason: "stop", Text: body}
	}}, script: func(ctx context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) error {
		for _, part := range []string{rec(s.RequestID, "open", `,"content_kind":"text"`), rec(s.RequestID, "append", `,"segment_seq":1,"text":"先去茶园吧。"`), rec(s.RequestID, "seal", `,"last_segment_seq":1`)} {
			if e := emit(runtime.ModelDelta{Text: part}); e != nil {
				return e
			}
		}
		return nil
	}}
	c := dmClient(t, predictionFaults{model, &lose}, "publish_frames")
	email, pass := random()[:16]+"@example.invalid", random()
	c.register(t, email, pass)
	other := separate(t, c)
	other.expect(t, password, random(), other.form(t, email, pass, "login"), 200)
	bot := c.create(t, random()).Bot
	grantDM(t, bot.ID)
	grantPrediction(t, bot.ID)
	want := func(who client, method, path, key, body, nonce string, status int) predictionResult {
		t.Helper()
		code, v, err := editorRequest(who, method, path, key, body, nonce)
		check(t, err)
		if code != status {
			t.Fatalf("%s %s got %d want %d", method, path, code, status)
		}
		return v
	}
	account := "/api/account"
	pref := func(name string, enable bool) {
		v := want(c, "GET", account, "", "", "", 200)
		body := fmt.Sprintf(`{"version":1,"expected_revision":%d,"%s":%t}`, v.Version, name, enable)
		want(c, "PATCH", account, random(), body, "", 200)
		want(c, "PATCH", account, random(), body, "", 409)
	}
	room := "/api/rooms/" + bot.DM
	path := room + "/composer-predictions"
	turn := func(q string) string {
		var input accepted
		read(t, c.call(t, room+"/messages", random(), fmt.Sprintf(`{"version":1,"body":%q}`, q), 202), &input)
		for until := time.Now().Add(4 * time.Second); time.Now().Before(until); {
			if fixture(t, "select count(*) from app.messages where reply_to_id='"+input.ID+"' and state='published'") != "1" {
				time.Sleep(25 * time.Millisecond)
				continue
			}
			var data struct {
				Messages []struct {
					ID, State string
					Revision  int    `json:"message_revision"`
					Parent    string `json:"reply_to_id"`
				}
			}
			read(t, c.call(t, room+"/messages", "", "", 200), &data)
			for _, m := range data.Messages {
				if m.Parent == input.ID && m.State == "published" {
					return fmt.Sprintf(`{"version":1,"answer_message_id":%q,"answer_revision":%d,"editor_nonce":"EDITOR"}`, m.ID, m.Revision)
				}
			}
			time.Sleep(25 * time.Millisecond)
		}
		t.Fatal("no final answer")
		return ""
	}
	createBody := func(s, n string) string { return strings.Replace(s, "EDITOR", n, 1) }
	nonce, key := editorNonce(), random()
	disabled := want(c, "POST", path, random(), createBody(turn("原问答"), nonce), "", 200)
	if disabled.Reason != "disabled" || count.Load() != 0 {
		t.Fatal("not opt-in")
	}
	pref("composer_prediction_enabled", true)
	pref("composer_feedback_enabled", true)
	input := turn("杭州上午去哪里")
	body := createBody(input, nonce)
	want(c, "POST", path, random(), strings.TrimSuffix(body, "}")+`,"draft":"never"}`, "", 422)
	otherNonce, otherKey := editorNonce(), random()
	type response struct {
		code   int
		result predictionResult
		err    error
		who    client
	}
	results := make(chan response, 2)
	for _, who := range []client{c, other} {
		go func() {
			k, n := key, nonce
			if who.Client != c.Client {
				k, n = otherKey, otherNonce
			}
			code, r, e := editorRequest(who, "POST", path, k, createBody(input, n), "")
			results <- response{code, r, e, who}
		}()
	}
	first, second := <-results, <-results
	check(t, first.err)
	check(t, second.err)
	if first.code != 202 {
		first, second = second, first
	}
	if first.code != 202 || second.code != 200 || second.result.Reason != "already_processed" {
		t.Fatalf("claim race %d %d %s", first.code, second.code, second.result.Reason)
	}
	if first.result.ID == "" {
		t.Fatal("missing receipt")
	}
	if first.who.Client != c.Client {
		c, other = other, c
		nonce, key = otherNonce, otherKey
		body = createBody(input, nonce)
	}
	if want(c, "POST", path, key, body, "", 202).ID != first.result.ID {
		t.Fatal("wrong replay")
	}
	want(c, "POST", path, key, createBody(input, editorNonce()), "", 409)
	poll := func(url, n string) predictionResult {
		for until := time.Now().Add(3 * time.Second); time.Now().Before(until); {
			v := want(c, "GET", url, "", "", n, 200)
			if v.State != "pending" {
				return v
			}
			time.Sleep(40 * time.Millisecond)
		}
		t.Fatal("pending timed out")
		return predictionResult{}
	}
	url := first.result.URL
	want(other, "GET", url, "", "", nonce, 404)
	want(c, "GET", url, "", "", editorNonce(), 404)
	ready := poll(url, nonce)
	if ready.Suggestion != "那下午去哪里比较好？" || count.Load() != 1 {
		t.Fatalf("expected one candidate %s %s calls=%d", ready.State, ready.Reason, count.Load())
	}
	if got := fixture(t, `select count(*) from run.runs where mode='maintenance' and session_writer_epoch is null and bot_lease_epoch is null;
 select count(*) from app.usage where purpose='composer_prediction';
 select count(*) from app.reservations where state='settled';
 select count(*) from app.messages;
 select count(*) from run.history_entries h join run.runs r on r.id=h.run_id where r.mode='maintenance'`); got != "1\n1\n3\n4\n0" {
		t.Fatal("isolation", got)
	}
	feedback := url + "/feedback"
	event := func(k, name string, code int) {
		want(c, "POST", feedback, k, fmt.Sprintf(`{"version":1,"event":%q}`, name), nonce, code)
	}
	event(random(), "accepted", 409)
	k := random()
	event(k, "shown", 200)
	event(k, "shown", 200)
	event(random(), "accepted", 200)
	event(random(), "dismissed", 409)
	event(random(), "sent_edited", 409)
	fixture(t, "update app.composer_predictions set expires_at=clock_timestamp()-interval '1 second'")
	want(c, "GET", url, "", "", nonce, 410)
	dispatched := func() {
		t.Helper()
		select {
		case <-slow:
		case <-time.After(2 * time.Second):
			t.Fatal("no dispatch")
		}
	}
	settled := func(id string, state string) {
		t.Helper()
		for until := time.Now().Add(3 * time.Second); time.Now().Before(until); {
			if got := fixture(t, "select h.state from app.reservations h join run.effects f on h.effect_id=f.id join app.composer_predictions p on p.root_id=f.root_id where p.id='"+id+"'"); got == state {
				return
			}
			time.Sleep(40 * time.Millisecond)
		}
		t.Fatal("unexpected reservation state", state)
	}
	for _, tt := range []struct{ q, state, reason string }{{"没有追问", "skipped", "no_suggestion"}, {"多字段", "failed", "invalid_output"}, {"慢回复", "cancelled", "edit"}} {
		n := editorNonce()
		v := want(c, "POST", path, random(), createBody(turn(tt.q), n), "", 202)
		if tt.state == "cancelled" {
			dispatched()
			for range 2 {
				want(c, "POST", v.URL+"/cancel", random(), `{"version":1,"reason":"edit"}`, n, 200)
			}
		}
		settled(v.ID, "settled")
		got := poll(v.URL, n)
		if got.State != tt.state || got.Reason != tt.reason || got.Suggestion != "" {
			t.Fatalf("unexpected %s %s", got.State, got.Reason)
		}
	}
	n := editorNonce()
	previous := createBody(turn("在途关停"), n)
	v := want(c, "POST", path, random(), previous, "", 202)
	dispatched()
	pref("composer_prediction_enabled", false)
	settled(v.ID, "settled")
	if got := poll(v.URL, n); got.State != "cancelled" || got.Suggestion != "" {
		t.Fatal("delivered after opt out")
	}
	want(c, "POST", v.URL+"/feedback", random(), `{"version":1,"event":"shown"}`, n, 403)
	pref("composer_prediction_enabled", true)
	if got := want(c, "POST", path, random(), previous, "", 200); got.Reason != "not_eligible" {
		t.Fatal("re-enabled previous turn")
	}
	versioned := createBody(turn("地图可以看吗"), n)
	var stale map[string]any
	check(t, json.Unmarshal([]byte(versioned), &stale))
	stale["answer_revision"] = 999
	invalid, err := json.Marshal(stale)
	check(t, err)
	if got := want(c, "POST", path, random(), string(invalid), "", 200); got.Reason != "not_eligible" {
		t.Fatal("stale version")
	}
	v = want(c, "POST", path, random(), versioned, "", 202)
	if got := poll(v.URL, n); got.State != "ready" {
		t.Fatal("no current suggestion")
	}
	start := count.Load()
	if v := want(c, "POST", path, random(), createBody(turn("验证码123456"), n), "", 200); v.Reason != "not_eligible" {
		t.Fatal("sensitive context")
	}
	want(c, "GET", v.URL, "", "", n, 403)
	body = createBody(turn("下个周末呢"), n)
	quota := " where quota_key='advanced.week' and tenant_id=(select tenant_id from app.bots where id='" + bot.ID + "')"
	original := fixture(t, "select used_units from app.quota_periods"+quota)
	fixture(t, "update app.quota_periods set used_units=limit_units*9/10"+quota)
	r := want(c, "POST", path, random(), body, "", 202)
	if v := poll(r.URL, n); v.Reason != "budget" || count.Load() != start {
		t.Fatalf("budget %s", v.Reason)
	}
	// Restore just the controlled quota fixture before testing the real deadline.
	fixture(t, "update app.quota_periods set used_units="+original+quota)
	lose.Store(true)
	lost := createBody(turn("周末日落几点呢"), n)
	v = want(c, "POST", path, random(), lost, "", 202)
	settled(v.ID, "disputed")
	if count.Load() != start+1 {
		t.Fatal("lost attempt count")
	}
	if got := want(c, "POST", path, random(), lost, "", 200); got.Reason != "already_processed" {
		t.Fatal("lost reply reissued")
	}
	if got := fixture(t, `select count(*) from run.effects f join app.composer_predictions c on c.root_id=f.root_id
       where f.state='unknown' and c.suggestion is null and f.dispatch_generation=1 and c.state in ('failed','expired')`); got != "1" {
		t.Fatal("lost evidence", got)
	}
	turn("普通输入仍然有效")
	if count.Load() != start+1 {
		t.Fatal("automatic retry")
	}
	pref("composer_prediction_enabled", false)
	if want(other, "GET", account, "", "", "", 200).Enabled {
		t.Fatal("preference not persistent")
	}
}

type onePrediction struct {
	runtime.ModelInterface
	called atomic.Bool
}

func (m *onePrediction) Complete(ctx context.Context, r *runtime.ModelRequest) (runtime.ModelReply, error) {
	if !m.called.CompareAndSwap(false, true) {
		return runtime.ModelReply{}, fmt.Errorf("isolated prediction already requested")
	}
	return m.ModelInterface.Complete(ctx, r)
}

func auditPredictionSession(t *testing.T, live bool) {
	t.Helper()
	t.Log(fixture(t, `select f.id,f.request_id,f.receipt->>'provider',f.args_ref#>>'{spec,Purpose}',h.state,h.consumed_amount,
 f.receipt#>>'{usage,Input}',f.receipt#>>'{usage,Output}',f.created_at,f.updated_at,
 h.reserved_amount,f.state,f.receipt->>'reason',f.args_ref#>>'{spec,ModelRef}',f.args_ref#>>'{spec,ModelConfigVersion}'
 from run.effects f join app.reservations h on h.effect_id=f.id order by f.created_at;
 select 'prediction timing',p.request_id,e.created_at as published,p.created_at as accepted,p.deadline,
 f.dispatch_evidence#>>'{events,0,request_started_at}',f.dispatch_evidence#>>'{events,-1,observed_at}'
 from app.composer_predictions p
 left join app.visible_events e on e.stream_id=p.room_id and e.event_key=p.answer_message_id
   and e.resource_revision=p.answer_revision and e.event_type='message.published'
 left join run.effects f on f.root_id=p.root_id and f.request_id=p.request_id
 order by p.created_at;
 select p.state,p.reason,p.created_at,p.expires_at,coalesce(k.event,'none')
 from app.composer_predictions p left join lateral jsonb_object_keys(p.feedback) k(event) on true
 order by p.created_at limit 24`))
	counts := fixture(t, `select count(*) from app.composer_predictions;
 select count(*) from app.usage where purpose='composer_prediction';
 select count(*) from app.reservations where state!='settled';
 select count(*) from app.messages where sender_kind='user';
 select count(*) from app.composer_predictions where feedback ? 'accepted';
 select count(*) from app.composer_predictions where feedback ? 'sent_edited'`)
	if live {
		expected := "2\n2\n0\n2\n2\n1"
		scenario := os.Getenv("PREDICTION_CASE")
		if scenario == "isolated" {
			if got := fixture(t, `select count(*) from run.effects where kind='model' and args_ref#>>'{spec,Purpose}'='dm.reply'
 and receipt->>'provider' like 'fixture-%';
 select count(*) from run.effects where kind='model' and args_ref#>>'{spec,Purpose}'='composer_prediction'
 and receipt->>'provider' like 'fixture-%'`); got != "1\n0" {
				t.Fatal("unexpected isolated source or mocked prediction", got)
			}
		}
		if scenario == "single" || scenario == "isolated" {
			expected = "1\n1\n0\n1\n1\n0"
		}
		if counts != expected {
			t.Fatal("real browser counts", counts)
		}
	}
	if !live && fixture(t, `select count(*) from app.composer_predictions where feedback ? 'sent_edited'`) != "1" {
		t.Fatal("missing edited send", counts)
	}
	if fixture(t, `select count(*) from run.history_entries h join run.runs r on r.id=h.run_id where r.mode='maintenance';
 select count(*) from app.messages where body like '%那下午去哪里比较好？%' and sender_kind='bot';
 select count(*) from app.composer_predictions where state<>'ready' and suggestion is not null`) != "0\n0\n0" {
		t.Fatal("candidate escaped")
	}
}
