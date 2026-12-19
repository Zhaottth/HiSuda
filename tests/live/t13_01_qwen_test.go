package live

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

const qwenID = "qwen3.8-27b"
const qwenCap = 64 << 10 // 本轮用户指定上限，含输出。

// 仅接收本卡合成输入。裸回环连接不继承代理，不跟随重定向或重试。
type qwenFixture struct {
	t           *testing.T
	transport   http.Transport
	trace       func([]byte)
	prepare     func(runtime.ModelSpec) runtime.ModelReply
	reentryMode string
}

func (q *qwenFixture) request(ctx context.Context, path string, body []byte, result any) error {
	method := http.MethodGet
	if body != nil {
		method = http.MethodPost
	}
	req, err := http.NewRequestWithContext(ctx, method, "http://127.0.0.1:1234"+path, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	res, err := q.transport.RoundTrip(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return fmt.Errorf("local HTTP %d", res.StatusCode)
	}
	return json.NewDecoder(io.LimitReader(res.Body, 1<<20)).Decode(result)
}

func localQwen(t *testing.T) *qwenFixture {
	t.Helper()
	q := &qwenFixture{t: t, transport: http.Transport{DisableKeepAlives: true}}
	var list struct {
		Models []struct {
			Key       string
			Display   string `json:"display_name"`
			Instances []struct {
				ID     string
				Config struct {
					Length int `json:"context_length"`
				}
			} `json:"loaded_instances"`
		}
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	check(t, q.request(ctx, "/api/v1/models", nil, &list))
	for _, m := range list.Models {
		if m.Key == qwenID && m.Display == "Qwen3.8 27B UD" && len(m.Instances) == 1 && m.Instances[0].ID == qwenID && m.Instances[0].Config.Length >= qwenCap {
			t.Log("local", m.Key, "loaded", m.Instances[0].Config.Length, "limit", qwenCap)
			return q
		}
	}
	t.Fatal("required local instance and window unavailable")
	return nil
}

func (*qwenFixture) Stream(context.Context, *runtime.ModelRequest, func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
	return runtime.ModelEnd{}, errors.New("local fixture requires complete response")
}

func (q *qwenFixture) Complete(ctx context.Context, r *runtime.ModelRequest) (runtime.ModelReply, error) {
	s, err := r.Claim()
	if err != nil {
		return runtime.ModelReply{}, err
	}
	// 重入测试固定计划和算术准备。archives 单独验证真实压缩，前台用受控回执。
	controlled := s.OutputMode == "task_plan" || s.OutputMode == "task_act"
	if q.prepare != nil && s.OutputMode == "publish_complete" {
		controlled = q.reentryMode == "archives" || (q.reentryMode == "correction" && len(s.Messages) >= 2 && strings.HasPrefix(s.Messages[len(s.Messages)-2].Content, "noise "))
	}
	if q.prepare != nil && controlled {
		out := q.prepare(s)
		out.RequestID = s.RequestID
		out.ProviderRequestID = "fixture-prepare-" + s.RequestID
		out.Usage = runtime.Usage{State: "confirmed", Input: 100, Output: 12}
		return out, nil
	}
	if s.OutputMode != "context.compact" && s.OutputMode != "publish_complete" && s.OutputMode != "text" {
		return runtime.ModelReply{}, errors.New("unexpected local mode")
	}
	wire, err := qwenWire(s.Messages, s.ToolSpecs, s.OutputLimit)
	if err != nil {
		return runtime.ModelReply{}, err
	}
	if len(wire) > 32<<10 {
		return runtime.ModelReply{}, errors.New("unexpected local payload")
	}
	if q.trace != nil {
		q.trace(wire)
	}
	reply, err := q.infer(ctx, wire, s.OutputLimit)
	reply.RequestID = s.RequestID
	if err != nil {
		q.t.Log("local", s.OutputMode, err)
		return reply, err
	}
	q.t.Log("local", s.OutputMode, reply.CompletionID, reply.Usage, "wire bytes", len(wire), "text bytes", len(reply.Text))
	if (s.OutputMode == "publish_complete") != (reply.Call.Name == "SendMessage") {
		return reply, errors.New("local response does not match authorized tool mode")
	}
	return reply, nil
}

// 与受限私聊相同，只允许本轮 SendMessage，归档不给工具。
func qwenWire(messages []runtime.Message, tools []runtime.ToolSpec, limit int) ([]byte, error) {
	body := map[string]any{"model": qwenID, "input": messages, "store": false, "temperature": 0, "max_output_tokens": limit}
	// 归档、纯文本与带改稿判断的测试不启用思考，保留原输出预算。
	if len(tools) == 0 || strings.Contains(tools[0].InputSchema, `"amend"`) {
		body["reasoning"] = map[string]string{"effort": "none"}
	}
	if len(tools) > 0 {
		if len(tools) != 1 || tools[0].Name != "SendMessage" {
			return nil, errors.New("unexpected local catalog")
		}
		t := tools[0]
		body["tools"] = []any{map[string]any{"type": "function", "name": t.Name, "description": t.Description, "parameters": json.RawMessage(t.InputSchema), "strict": true}}
		body["parallel_tool_calls"] = false
		body["tool_choice"] = "required"
	}
	return json.Marshal(body)
}

func (q *qwenFixture) infer(ctx context.Context, wire []byte, limit int) (runtime.ModelReply, error) {
	var resp struct {
		ID, Model, Status string
		Store             bool
		Usage             struct {
			Input   int `json:"input_tokens"`
			Output  int `json:"output_tokens"`
			Total   int `json:"total_tokens"`
			Details struct {
				Cached *int `json:"cached_tokens"`
			} `json:"input_tokens_details"`
		}
		Output []struct {
			Type, Status, Name, Arguments string
			CallID                        string `json:"call_id"`
			Content                       []struct{ Type, Text string }
		}
	}
	var r runtime.ModelReply
	if err := q.request(ctx, "/v1/responses", wire, &resp); err != nil {
		return r, err
	}
	u := resp.Usage
	cached := u.Details.Cached
	if resp.ID == "" || resp.Model != qwenID || resp.Store || resp.Status != "completed" || u.Input <= 0 || u.Output <= 0 || u.Output > limit || u.Total != u.Input+u.Output || u.Input+limit > qwenCap || cached == nil || *cached < 0 || *cached > u.Input {
		return r, fmt.Errorf("invalid local receipt status=%s in=%d out=%d cache_known=%t", resp.Status, u.Input, u.Output, cached != nil)
	}
	// 真实计量仅在专库做模拟结算，不把它作为上游供应商单据。
	r = runtime.ModelReply{ProviderRequestID: "fixture-qwen-" + resp.ID, CompletionID: resp.ID, Model: resp.Model,
		Usage: runtime.Usage{State: "confirmed", Input: u.Input, Output: u.Output, CacheKnown: true, CachedInput: *cached}}
	for _, o := range resp.Output {
		if o.Type == "reasoning" {
			continue
		}
		// 本机模型可能在工具前附带一段说明。只有工具参数能进入发布校验。
		if r.FinishReason == "stop" && o.Type == "function_call" {
			r.Text, r.FinishReason = "", ""
		}
		if o.Status != "completed" || r.FinishReason != "" {
			return r, fmt.Errorf("partial or duplicate local answer first=%s next=%s status=%s", r.FinishReason, o.Type, o.Status)
		}
		switch {
		case o.Type == "function_call" && o.Name == "SendMessage" && o.CallID != "" && json.Valid([]byte(o.Arguments)):
			r.Call = runtime.ToolCall{Name: o.Name, Arguments: o.Arguments, ID: o.CallID}
			r.FinishReason = "tool_calls"
		case o.Type == "message" && len(o.Content) == 1 && o.Content[0].Type == "output_text":
			r.Text = o.Content[0].Text
			r.FinishReason = "stop"
		default:
			return r, fmt.Errorf("unexpected local output %s", o.Type)
		}
	}
	if r.FinishReason == "" {
		return r, errors.New("missing local answer")
	}
	return r, nil
}

func waitLocalMessage(t *testing.T, id string, i int) {
	t.Helper()
	for deadline := time.Now().Add(49 * time.Second); time.Now().Before(deadline); {
		if fixture(t, "select count(*) from app.messages where reply_to_id='"+id+"'") == "1" {
			return
		}
		if fixture(t, "select count(*) from run.runs where state='interrupted'") != "0" {
			t.Fatal("foreground interrupted", i, id)
		}
		time.Sleep(180 * time.Millisecond)
	}
	t.Fatal("local reply timeout", id)
}

func checkLocalReentry(t *testing.T, version, mode string) {
	t.Helper()
	const scope = " from run.effects where receipt->>'provider' like 'fixture-qwen-%' and receipt#>>'{usage,CacheKnown}'='true'"
	want := "201"
	if mode == "archives" {
		want = "0"
	} else if mode == "correction" {
		want = "1"
	}
	if fixture(t, "select count(distinct receipt->>'provider')"+scope+" and args_ref#>>'{spec,OutputMode}'='publish_complete'") != want ||
		fixture(t, "select count(distinct receipt->>'provider')"+scope+" and args_ref#>>'{spec,OutputMode}'='context.compact'") != version {
		t.Fatal("local calls and archive versions differ")
	}
	t.Log("local requests, input, output, cached", fixture(t, "select count(*),sum((receipt#>>'{usage,Input}')::int),sum((receipt#>>'{usage,Output}')::int),sum((receipt#>>'{usage,CachedInput}')::int)"+scope))
}

func qwenPrefix(t *testing.T) {
	q := localQwen(t)
	var current, first []byte
	q.trace = func(wire []byte) { current = wire }
	// 每次从相同历史开始，分别只改一项动态输入。
	base := runtime.TurnContext{Now: time.Unix(1000000000, 0).UTC(), Zone: "Asia/Taipei", Task: &runtime.TaskSnapshot{Version: "v1", Text: "review"}, Recall: []runtime.RecallItem{{Source: "fixture", Text: "yellow"}}}
	const marker = "runtime_context="
	a := runtime.NewAgent(q)
	if _, err := a.RunAgent(t.Context(), strings.Repeat("x", runtime.MaxInputBytes+1), base, nil); err == nil || current != nil || len(a.History()) != 0 {
		t.Fatal("oversize input reached the model or history")
	}
	run := func(prompt string, turn runtime.TurnContext) {
		t.Helper()
		current = nil
		ends, err := a.RunAgent(t.Context(), prompt, turn, nil)
		check(t, err)
		if len(ends) != 1 || strings.TrimSpace(ends[0].Text) != "OK" || bytes.Count(current, []byte(marker)) != 1 {
			t.Fatal("incomplete response or repeated context")
		}
		for _, h := range a.History() {
			if strings.Contains(h.Message.Content, marker) {
				t.Fatal("dynamic block entered history")
			}
		}
	}
	for i := range 4 {
		a = runtime.NewAgent(q)
		run("Colors: "+strings.Repeat("蓝色 blue ", 80)+"Reply with OK only.", base)
		turn := base
		switch i {
		case 1:
			turn.Zone = "Asia/Tokyo"
		case 2:
			turn.Task = &runtime.TaskSnapshot{Version: "v2", Text: "review"}
		case 3:
			turn.Recall = []runtime.RecallItem{{Source: "fixture", Text: "green"}}
		}
		run("Confirm the colors. Reply with OK only.", turn)
		if i == 0 {
			first = current
			continue
		}
		pos := bytes.Index(first, []byte(marker)) + len(marker)
		n := 0
		for n < min(len(first), len(current)) && first[n] == current[n] {
			n++
		}
		if n < pos || n == len(first) || n == len(current) {
			t.Fatal("dynamic change not isolated", i, n, pos)
		}
		t.Log("dynamic variation", i, "history through", pos, "common bytes", n)
	}
	for _, prompt := range []string{"Second check. Reply with OK only.", "Third check. Reply with OK only."} {
		run(prompt, base)
		if bytes.Contains(current, []byte("green")) {
			t.Fatal("stale recall after append")
		}
	}
	if len(a.History()) != 8 {
		t.Fatal("lost history")
	}
}

func TestT1301Local(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" || os.Getenv("HISUDA_TEST_T1301_QWEN") != "loopback" {
		t.Skip("requires isolated PG and explicit local model")
	}
	if os.Getenv("HISUDA_LIVE") != "" {
		t.Fatal("conflicting live modes")
	}
	t.Run("prefix", qwenPrefix)
	t.Run("window", func(t *testing.T) {
		q := localQwen(t)
		const limit = 256
		// 只对本固定单词样本按重复次数预算，另留 256 给模板和两端标记。
		build := func(n int) ([]byte, error) {
			if n < 1 || n > qwenCap-limit-256 {
				return nil, errors.New("window budget exceeded")
			}
			prompt := "The start code is LIME97." + strings.Repeat(" blue", n) + " The end code is PEAR36. Return only the start code, a slash and the end code."
			return qwenWire([]runtime.Message{{Role: "user", Content: prompt}}, nil, limit)
		}
		if _, err := build(qwenCap - limit - 256 + 1); err == nil {
			t.Fatal("excess request admitted")
		}
		wire, err := build(qwenCap - limit - 256)
		check(t, err)
		ctx, cancel := context.WithTimeout(t.Context(), 4*time.Minute)
		defer cancel()
		r, err := q.infer(ctx, wire, limit)
		check(t, err)
		t.Log("local near limit", r.CompletionID, r.Usage)
		if r.Usage.Input < 65000 || strings.TrimSpace(r.Text) != "LIME97/PEAR36" {
			t.Fatal("lost marker or short context")
		}
	})
}
