package providers

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"image"
	"image/png"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

func TestT2204(t *testing.T) {
	t.Run("model_protocols", func(t *testing.T) {
		t.Run("three_fields", TestTaskActionResponses)
		t.Run("matrix", testMatrix)
		t.Run("fences", testProtocolFences)
		var disabled Protocols
		if disabled.ValidateModel(runtime.ModelSpec{Purpose: "skydive"}) == nil {
			t.Fatal("unconfigured advanced request")
		}
		for _, p := range []string{"chat", "work", "decision", "dm.reply", "child.inspect"} {
			if disabled.ValidateModel(runtime.ModelSpec{Purpose: p}) == nil {
				t.Fatal("unconfigured role")
			}
		}
	})
}

func wireEvents(name string, tool bool) []string {
	switch name {
	case "anthropic":
		block := "text"
		delta := `{"type":"text_delta","text":"a"}`
		stop := "end_turn"
		if tool {
			block = "tool_use"
			delta = `{"type":"input_json_delta","partial_json":"{}"}`
			stop = "tool_use"
		}
		return []string{`{"type":"message_start","message":{"id":"r","model":"m","usage":{"input_tokens":8,"cache_read_input_tokens":2}}}`,
			fmt.Sprintf(`{"type":"content_block_start","index":0,"content_block":{"type":"%s","id":"id","name":"discover"}}`, block),
			`{"type":"content_block_delta","index":0,"delta":` + delta + `}`,
			`{"type":"content_block_stop","index":0}`,
			fmt.Sprintf(`{"type":"message_delta","delta":{"stop_reason":"%s"},"usage":{"output_tokens":1}}`, stop), `{"type":"message_stop"}`}
	case "gemini":
		part := `{"text":"a"}`
		if tool {
			part = `{"functionCall":{"name":"discover","args":{}}}`
		}
		return []string{`{"responseId":"r","modelVersion":"m","candidates":[{"content":{"parts":[` + part + `]}}]}`,
			`{"responseId":"r","modelVersion":"m","candidates":[{"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":10,"candidatesTokenCount":1,"cachedContentTokenCount":2}}`}
	case "openai-responses":
		item := `{"id":"m","type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"aa"}]}`
		delta := `{"type":"response.output_text.delta","item_id":"m","output_index":0,"content_index":0,"delta":"a"}`
		body := []string{`{"type":"response.output_item.added","output_index":0,"item":{"type":"message","id":"m","role":"assistant"}}`,
			delta, delta, `{"type":"response.output_text.done","item_id":"m","output_index":0,"content_index":0,"text":"aa"}`}
		if tool {
			item = `{"type":"function_call","status":"completed","id":"fc","call_id":"cid","name":"discover","arguments":"{}"}`
			body = []string{`{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc","call_id":"cid","name":"discover","arguments":""}}`,
				`{"type":"response.function_call_arguments.delta","item_id":"fc","output_index":0,"delta":"{}"}`,
				`{"type":"response.function_call_arguments.done","item_id":"fc","output_index":0,"arguments":"{}"}`}
		}
		return append(append([]string{`{"type":"response.created","response":{"id":"r","model":"m"}}`}, body...),
			`{"type":"response.output_item.done","output_index":0,"item":`+item+`}`,
			`{"type":"response.completed","response":{"id":"r","model":"m","status":"completed","output":[`+item+`],"usage":{"input_tokens":10,"input_tokens_details":{"cached_tokens":2},"output_tokens":1}}}`)
	}
	delta := `{"content":"a"}`
	stop := "stop"
	if tool {
		delta = `{"tool_calls":[{"id":"id","index":0,"type":"function","function":{"name":"discover","arguments":"{"}}]}`
		stop = "tool_calls"
	}
	out := []string{`{"id":"r","model":"m","choices":[{"index":0,"delta":` + delta + `}]}`}
	if tool {
		out = append(out, `{"id":"r","model":"m","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"}"}}]}}]}`)
	}
	return append(out, `{"id":"r","model":"m","choices":[{"index":0,"delta":{},"finish_reason":"`+stop+`"}]}`,
		`{"id":"r","model":"m","choices":[],"usage":{"prompt_tokens":10,"completion_tokens":1,"prompt_tokens_details":{"cached_tokens":2}}}`, "[DONE]")
}

const chatReply = `{"task_description":"","actions":[],"reply":"合成回复"}`

func protocolFixture(t *testing.T, name string) (ProtocolProfile, runtime.ModelSpec, *atomic.Int32) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		data, _ := io.ReadAll(r.Body)
		var obj map[string]json.RawMessage
		if json.Unmarshal(data, &obj) != nil || r.Header.Get("Authorization") != "" || r.Method != "POST" {
			t.Error("unexpected wire")
		}
		w.Header().Set("Content-Type", "text/event-stream")
		w.Header().Set("X-Request-Id", "req")
		events := wireEvents(name, obj["tools"] != nil)
		if bytes.Contains(obj["tools"], []byte("TaskAction")) {
			args, _ := json.Marshal(chatReply)
			rest, _ := json.Marshal(chatReply[1:])
			for i, e := range events {
				// 兼容协议保留原两段参数，原生协议分别使用字符串与对象。
				events[i] = strings.NewReplacer("discover", "TaskAction", `"{}"`, string(args), `"args":{}`, `"args":`+chatReply, `"arguments":"}"`, `"arguments":`+string(rest)).Replace(e)
			}
		}
		if r.URL.Path == "/cut" {
			events = events[:1]
		}
		for _, e := range events {
			if _, err := fmt.Fprintf(w, "data: %s\n\n", e); err != nil {
				return
			}
			w.(http.Flusher).Flush()
			time.Sleep(3 * time.Millisecond)
		}
	}))
	t.Cleanup(srv.Close)
	v := ProtocolProfile{Provider: name, Endpoint: srv.URL, Account: "acct", Purpose: "work", Version: "v", Model: "m", Stream: true, Meter: true, Cancel: true, Tools: true, MaxOutput: 128, WindowBytes: 8192,
		Authorize: func(runtime.ModelSpec) bool { return true }, Observe: func(runtime.ModelSpec, runtime.Usage) {}}
	s := runtime.ModelSpec{Account: "acct", Purpose: "work", ModelRef: "m", ModelConfigVersion: "v", OutputMode: "text", OutputLimit: 128, RequestID: "request", RootID: "root", RunID: "run", SourceSnapshotRef: "source", InputIDs: []string{"in"}, Deadline: time.Now().Add(4 * time.Second), Messages: []runtime.Message{{Role: "system", Content: "work"}, {Role: "user", Content: "合成"}}}
	return v, s, &calls
}

func testMatrix(t *testing.T) {
	for _, name := range []string{"openai-chat", "openai-responses", "anthropic", "gemini", "deepseek", "kimi", "qwen", "hunyuan"} {
		t.Run(name, func(t *testing.T) {
			v, s, calls := protocolFixture(t, name)
			chat := v
			chat.Purpose = "dm.reply"
			chat.Frames = true
			chat.WindowBytes = 32768
			p, err := NewIsolatedProtocols(v, chat)
			if err != nil {
				t.Fatal(err)
			}
			var text string
			end, err := p.send(t.Context(), s, func(d runtime.ModelDelta) error { text += d.Text; return nil })
			if err != nil || end.Text != text || text == "" || end.Usage.Input != 10 || end.Usage.CachedInput != 2 || end.Usage.Output != 1 {
				t.Fatal(err, end)
			}
			s.RequestID = "cancel"
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			end, err = p.send(ctx, s, func(runtime.ModelDelta) error { cancel(); return nil })
			if err == nil || end.State != "canceled" || end.Text != "" {
				t.Fatal("cancel", err)
			}
			s.RequestID = "tool"
			tool, _ := runtime.WorkSpec("work", "discover")
			s.ToolSpecs = []runtime.ToolSpec{tool}
			end, err = p.send(t.Context(), s, nil)
			if err != nil || end.Call.Name != "discover" || end.Call.Arguments != "{}" || end.Text != "" {
				t.Fatal(err, end)
			}
			main := s
			main.Purpose = "dm.reply"
			main.OutputMode = "publish_complete"
			main.RequestID = "main"
			main.AudienceScopeRef = "room"
			main.RequestSourceManifestRef = "source"
			main.ReleaseManifestRef = "release"
			if p.ValidateModel(main) == nil {
				t.Fatal("work tool leaked into chat")
			}
			action := runtime.TaskActionTool()
			action.Target = main.AudienceScopeRef
			main.ToolSpecs = []runtime.ToolSpec{action}
			end, err = p.send(t.Context(), main, nil)
			if err != nil || end.Call.Name != "TaskAction" || end.Call.Arguments != chatReply {
				t.Fatal("chat tool", err)
			}
			main.ToolSpecs = nil
			main.OutputMode = "publish_frames"
			main.RequestID = "frames"
			main.ResponseSchema = main.RequestID
			text = ""
			end, err = p.send(t.Context(), main, func(d runtime.ModelDelta) error { text += d.Text; return nil })
			if err != nil || text == "" || text != end.Text {
				t.Fatal("frame transport", err)
			}
			main.ReleaseManifestRef = ""
			if p.ValidateModel(main) == nil {
				t.Fatal("missing release")
			}
			s.Messages[1].Content = strings.Repeat("长", 4096)
			if p.ValidateModel(s) == nil || calls.Load() != 5 {
				t.Fatal("window overflow")
			}
		})
	}
}

func testProtocolFences(t *testing.T) {
	v, s, calls := protocolFixture(t, "openai-chat")
	v.Endpoint += "/cut"
	var usage runtime.Usage
	v.Observe = func(_ runtime.ModelSpec, u runtime.Usage) { usage = u }
	p, err := NewIsolatedProtocols(v)
	if err != nil {
		t.Fatal(err)
	}
	for range 2 {
		if _, e := p.send(t.Context(), s, nil); e == nil {
			t.Fatal("partial")
		}
	}
	if calls.Load() != 1 || usage.State != "unknown" {
		t.Fatal("repeated unknown", usage)
	}
	wrong := s
	wrong.Account = "other"
	if p.ValidateModel(wrong) == nil {
		t.Fatal("account")
	}
	wrong = s
	wrong.ToolSpecs = []runtime.ToolSpec{runtime.TaskActionTool()}
	if p.ValidateModel(wrong) == nil {
		t.Fatal("role")
	}
	v.Endpoint = strings.TrimSuffix(v.Endpoint, "/cut")
	valid := true
	v.Authorize = func(runtime.ModelSpec) bool { return valid }
	v.Purpose = "child.inspect"
	s.Purpose = v.Purpose
	p, err = NewIsolatedProtocols(v)
	if err != nil {
		t.Fatal(err)
	}
	wrong = s
	tool, _ := runtime.WorkSpec("work", "discover")
	wrong.ToolSpecs = []runtime.ToolSpec{tool}
	if p.ValidateModel(wrong) == nil {
		t.Fatal("inspection tools")
	}
	if end, e := p.send(t.Context(), s, func(runtime.ModelDelta) error { valid = false; return nil }); e == nil || end.Text != "" || end.Termination != runtime.TerminationRevoked {
		t.Fatal("late revoke", e)
	}
	valid = true
	sky := v
	sky.Tools = false
	sky.Purpose = "skydive"
	sky.Account = "sky"
	sky.Version = "sky-v"
	g := SkyGrant{Device: "screen", Epoch: 2, Account: "sky", Root: "root", Entitled: true, Enabled: true, Consent: true, View: true, Control: true, Remaining: 160, Expires: time.Now().Add(time.Minute)}
	sky.Sky = &SkydiveProfile{Device: "screen", Epoch: 2, Continuous: true, InputLimit: 32, SessionLimit: 171, Check: func(runtime.ModelSpec) SkyGrant { return g }}
	if _, e := NewIsolatedProtocols(v, sky); e == nil {
		t.Fatal("shared endpoint")
	}
	sky.Endpoint += "/sky"
	observed := 0
	sky.Observe = func(s runtime.ModelSpec, u runtime.Usage) {
		if s.Purpose != "skydive" || u.Output != 1 || s.Observation != nil || s.Messages != nil {
			t.Error("mixed usage")
		}
		observed++
	}
	p, err = NewIsolatedProtocols(v, sky)
	if err != nil {
		t.Fatal(err)
	}
	var frame bytes.Buffer
	if err := png.Encode(&frame, image.NewRGBA(image.Rect(0, 0, 2, 2))); err != nil {
		t.Fatal(err)
	}
	s.Observation = &runtime.ScreenObservation{Device: "screen", Epoch: 2, Sequence: 1, PNG: frame.Bytes()}
	if p.ValidateModel(s) == nil {
		t.Fatal("ordinary screen")
	}
	s.Messages = s.Messages[1:]
	s.Purpose = "skydive"
	s.Account = "sky"
	s.ModelConfigVersion = "sky-v"
	for _, change := range []func(){func() { g.Remaining-- }, func() { g.Entitled = false }, func() { g.View = false }, func() { g.Epoch++ }, func() { g.Consent = false }, func() { g.Root = "other" }, func() { g.Control = false }} {
		old := g
		change()
		if p.ValidateModel(s) == nil {
			t.Fatal("advanced bypass")
		}
		g = old
	}
	for i := range 2 {
		s.Observation.Continuous = i == 1
		s.Observation.Sequence = int64(i + 1)
		s.RequestID = fmt.Sprint(i)
		if _, e := p.send(t.Context(), s, nil); e != nil {
			t.Fatal(e)
		}
	}
	s.RequestID = "old-frame"
	if _, e := p.send(t.Context(), s, nil); e == nil || e.Error() != "stale_observation" {
		t.Fatal("repeated frame", e)
	}
	s.Observation.Sequence++
	s.RequestID = "over-budget"
	if _, e := p.send(t.Context(), s, nil); e == nil || e.Error() != "skydive_budget_exhausted" {
		t.Fatal("session budget", e)
	}
	if observed != 2 {
		t.Fatal("missing independent usage")
	}
}
