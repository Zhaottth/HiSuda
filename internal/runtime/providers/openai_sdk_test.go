package providers

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

type sdkRoundTrip func(*http.Request) (*http.Response, error)

func (f sdkRoundTrip) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func sdkFixture(t *testing.T) (OpenAISDK, runtime.ModelSpec) {
	t.Helper()
	t.Setenv(runtime.DevKey, "sdk-offline-only")
	t.Setenv("OPENAI_BASE_URL", "https://invalid.example/")
	t.Setenv("OPENAI_API_KEY", "ambient")
	t.Setenv("OPENAI_PROJECT_ID", "ambient")
	t.Setenv("OPENAI_ORG_ID", "ambient")
	m := OpenAISDK{Chat: DevSDKProfile()}
	m.transport = sdkRoundTrip(func(*http.Request) (*http.Response, error) { t.Fatal("unexpected send"); return nil, nil })
	return m, runtime.ModelSpec{RequestID: "req1", Account: m.Chat.Account, RootID: "root", RunID: "run", Purpose: "dev_chat",
		ModelRef: runtime.DevModel, ModelConfigVersion: runtime.DevVersion, InputIDs: []string{"in"}, SourceSnapshotRef: "source",
		RequestSourceManifestRef: "manifest", OutputMode: "text", OutputLimit: 512, Deadline: time.Now().Add(5 * time.Second),
		Messages: []runtime.Message{{Role: "system", Content: "fixed"}, {Role: "user", Content: "alpha"}}}
}

func sdkResponse(status int, body io.Reader) *http.Response {
	return &http.Response{StatusCode: status, Header: http.Header{"Content-Type": {"text/event-stream"}, "X-Request-Id": {"req_synthetic"}}, Body: io.NopCloser(body)}
}

func sdkWire(t *testing.T, r *http.Request, target string) []byte {
	t.Helper()
	if r.URL.String() != target || r.Method != "POST" || r.GetBody != nil ||
		r.Header.Get("X-Client-Request-Id") != "req1" || r.Header.Get("Authorization") != "Bearer sdk-offline-only" ||
		r.Header.Get("OpenAI-Organization") != "" || r.Header.Get("OpenAI-Project") != "" {
		t.Fatal("unexpected SDK target, account or request identity")
	}
	defer r.Body.Close()
	b, e := io.ReadAll(r.Body)
	if e != nil {
		t.Fatal(e)
	}
	return b
}

func sdkEvents(tail string) string {
	const head = "data: " + `{"id":"item","model":"` + runtime.DevModel + `","object":"chat.completion.chunk","choices":`
	return head + tail + "}\n\n"
}

// Exercise the actual metered CLI loop over three turns. Only the final
// HTTP round trip is local. No credential or upstream completion is needed.
func TestSDKSession(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	if os.Getenv("HISUDA_LIVE") != "" {
		t.Fatal("isolated database only")
	}
	t.Setenv("HISUDA_DEV_TOOLS", "")
	m, _ := sdkFixture(t)
	cfg, err := runtime.ReadDevConfig("../../../deploy/dev.toml")
	if err != nil {
		t.Fatal(err)
	}
	var prev []byte
	ids := map[string]bool{}
	m.transport = sdkRoundTrip(func(r *http.Request) (*http.Response, error) {
		defer r.Body.Close()
		id := r.Header.Get("X-Client-Request-Id")
		if id == "" || ids[id] || r.URL.String() != endpoint || r.Header.Get("Authorization") != "Bearer sdk-offline-only" {
			t.Fatal("invalid SDK dispatch")
		}
		n := len(ids)
		ids[id] = true
		wire, err := io.ReadAll(r.Body)
		var body chatBody
		if err != nil || json.Unmarshal(wire, &body) != nil || len(body.Messages) != 3+n*2 || body.Stream || body.Store ||
			bytes.Count(wire, []byte("runtime_context=")) != 1 || !strings.Contains(body.Messages[2+n*2].Content, "runtime_context=") {
			t.Fatal("missing or retained dynamic material")
		}
		for i := 0; i < n; i++ {
			if body.Messages[2+i*2].Role != "user" || body.Messages[3+i*2] != (runtime.Message{Role: "assistant", Content: "ok"}) {
				t.Fatal("history role order")
			}
		}
		offset := bytes.Index(wire, []byte("runtime_context="))
		if prev != nil && !bytes.HasPrefix(wire, prev) {
			t.Fatal("common history rewritten")
		}
		// The leading two newlines that delimit this turn's tail disappear
		// when the raw user input is appended to history.
		prev = bytes.TrimSuffix(wire[:offset], []byte(`\n\n`))
		t.Logf("turn=%d dynamic=%d prefix_sha256=%x", n+1, offset, sha256.Sum256(prev))
		res := sdkResponse(200, strings.NewReader(`{"id":"item","model":"`+runtime.DevModel+`","choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"ok"}}],"usage":{"prompt_tokens":90,"completion_tokens":2,"prompt_tokens_details":{"cached_tokens":15}}}`))
		res.Header.Set("Content-Type", "application/json")
		res.Header.Set("X-Request-Id", "fixture-"+id)
		return res, nil
	})
	var out, diag bytes.Buffer
	code := runtime.ChatSession(t.Context(), strings.NewReader("alpha\nbeta\ngamma\n"), &out, &diag, m, false, true, cfg.Database, "", false)
	if code != 0 || len(ids) != 3 || out.String() != "ok\nok\nok\n" {
		t.Fatalf("SDK session: exit %d calls=%d %s", code, len(ids), diag.String())
	}
}

const sdkUsage = `[],"usage":{"prompt_tokens":90,"prompt_tokens_details":{"cached_tokens":15},"completion_tokens":2,"total_tokens":92}`

// One event per read. Deliberately separate the first two text timestamps.
type sdkReader struct{ events []string }

func (r *sdkReader) Read(p []byte) (int, error) {
	if len(r.events) == 0 {
		return 0, io.EOF
	}
	time.Sleep(2 * time.Millisecond)
	n := copy(p, r.events[0])
	r.events[0] = r.events[0][n:]
	if r.events[0] == "" {
		r.events = r.events[1:]
	}
	return n, nil
}

func TestT0803(t *testing.T) {
	t.Run("responses_and_prefix", testSDKResponses)
	t.Run("sdk_stream", func(t *testing.T) {
		m, s := sdkFixture(t)
		part := sdkEvents(`[{"index":0,"delta":{"content":"Hi"}}]`)
		finish := sdkEvents(`[{"index":0,"delta":{},"finish_reason":"stop"}]`)
		usage := sdkEvents(sdkUsage)
		done := "data: [DONE]\n\n"
		for _, tc := range []struct {
			name, code string
			events     []string
		}{
			{"ok", "", []string{part, part, finish, usage, done}},
			{"missing_usage", "usage_unknown", []string{part, part, finish, done}},
			{"duplicate_usage", "invalid_usage", []string{part, part, finish, usage, usage, done}},
			{"disconnect", "interrupted", []string{part, part, finish}},
			{"model_change", "model_mismatch", []string{strings.Replace(part, runtime.DevModel, "other", 1)}},
			{"wrong_role", "invalid_role", []string{sdkEvents(`[{"index":0,"delta":{"role":"user","content":"Hi"}}]`)}},
			{"tool_in_chat", "tools_disabled", []string{sdkEvents(`[{"index":0,"delta":{"tool_calls":[]}}]`)}},
		} {
			t.Run(tc.name, func(t *testing.T) {
				calls := 0
				m.transport = sdkRoundTrip(func(r *http.Request) (*http.Response, error) {
					calls++
					wire := sdkWire(t, r, endpoint)
					var b chatBody
					if json.Unmarshal(wire, &b) != nil || b.Model != s.ModelRef || b.Limit != 512 || b.Reasoning != "low" || !b.Stream || b.Options == nil || !b.Options.IncludeUsage ||
						!bytes.Contains(wire, []byte(`"store":false`)) || bytes.Contains(wire, []byte("tools")) || len(b.Messages) != 2 || b.Messages[0] != s.Messages[0] || b.Messages[1] != s.Messages[1] {
						t.Fatal("changed SDK chat payload")
					}
					return sdkResponse(200, &sdkReader{tc.events}), nil
				})
				var got string
				end, err := m.call(t.Context(), s, func(d runtime.ModelDelta) error { got += d.Text; return nil })
				if calls != 1 || end.ProviderRequestID != "req_synthetic" || end.RequestID != s.RequestID {
					t.Fatalf("calls=%d error=%v", calls, err)
				}
				if tc.code != "" {
					if err == nil || err.Error() != tc.code || end.State == "completed" || end.Usage.State != "unknown" {
						t.Fatalf("want %s got %v %+v", tc.code, err, end.Usage)
					}
					return
				}
				if err != nil || got != "HiHi" || end.State != "completed" || got != end.Text ||
					end.Usage != (runtime.Usage{State: "confirmed", Input: 90, Output: 2, CachedInput: 15, CacheKnown: true}) {
					t.Fatalf("invalid terminal %v %+v", err, end)
				}
			})
		}
	})
	t.Run("text_only", func(t *testing.T) {
		m, s := sdkFixture(t)
		for _, tc := range []struct{ message, code string }{
			{`{"role":"user","content":"ok"}`, "invalid_role"},
			{`{"role":"assistant","content":"ok","tool_calls":[{}]}`, "tools_disabled"},
			{`{"role":"assistant","content":"ok","function_call":{}}`, "tools_disabled"},
			{`{"role":"assistant","content":"ok"}`, "usage_unknown"},
		} {
			m.transport = sdkRoundTrip(func(r *http.Request) (*http.Response, error) {
				sdkWire(t, r, endpoint)
				return sdkResponse(200, strings.NewReader(`{"id":"item","model":"`+runtime.DevModel+`","choices":[{"finish_reason":"stop","message":`+tc.message+`}]}`)), nil
			})
			end, err := m.call(t.Context(), s, nil)
			if err == nil || err.Error() != tc.code || end.State == "completed" || end.Call != (runtime.ToolCall{}) {
				t.Fatalf("expected %s, got %v", tc.code, err)
			}
		}
	})
	t.Run("no_retry", func(t *testing.T) {
		m, s := sdkFixture(t)
		for status, code := range map[int]string{0: "transport_error", 307: "upstream_error", 401: "authentication_failed", 408: "upstream_error", 409: "upstream_error", 429: "rate_limited", 500: "upstream_error"} {
			calls := 0
			m.transport = sdkRoundTrip(func(r *http.Request) (*http.Response, error) {
				calls++
				sdkWire(t, r, endpoint)
				if status == 0 {
					return nil, errors.New("private failure")
				}
				resp := sdkResponse(status, strings.NewReader("private failure"))
				resp.Header.Set("Location", endpoint)
				resp.Header.Set("x-should-retry", "true")
				return resp, nil
			})
			end, err := m.call(t.Context(), s, nil)
			if err == nil || err.Error() != code || calls != 1 || end.Usage.State != "unknown" {
				t.Fatalf("status=%d %v calls=%d", status, err, calls)
			}
		}
	})
	t.Run("permit_and_routes", func(t *testing.T) {
		m, s := sdkFixture(t)
		req, err := runtime.NewDevRequest("test")
		if err != nil {
			t.Fatal(err)
		}
		if _, err = m.Complete(t.Context(), req); err == nil || err.Error() != "dispatch_required" {
			t.Fatal("unpaid request")
		}
		if _, err = runtime.NewAgent(m).RunAgent(t.Context(), "test", runtime.TurnContext{}, nil); err == nil || err.Error() != "dispatch_required" {
			t.Fatal("missing store")
		}
		for _, purpose := range []string{"work", "child.inspect", "skydive", "composer_prediction", "unknown"} {
			s.Purpose = purpose
			if m.ValidateModel(s) == nil {
				t.Fatal("cross-role fallback", purpose)
			}
		}
		s.Purpose = "work"
		m.Work = m.Chat
		if err = m.ValidateModel(s); err != nil {
			t.Fatal(err)
		}
		s.Messages = append(s.Messages, runtime.Message{Role: "assistant", Content: "private"})
		if m.ValidateModel(s) == nil {
			t.Fatal("private history admitted")
		}
		s.Messages = s.Messages[:2]
		s.Purpose, s.OutputLimit = "child.inspect", 128
		m.Inspection = m.Work
		if err = m.ValidateModel(s); err != nil {
			t.Fatal(err)
		}
		s.ToolSpecs = []runtime.ToolSpec{runtime.TaskActionTool()}
		if m.ValidateModel(s) == nil {
			t.Fatal("inspection obtained chat tools")
		}
		s.Purpose, s.OutputLimit = "work", 512
		if m.ValidateModel(s) == nil {
			t.Fatal("worker obtained chat tools")
		}
		s.ToolSpecs = nil
		s.ModelConfigVersion += "x"
		if m.ValidateModel(s) == nil {
			t.Fatal("version drift")
		}
		s.ModelConfigVersion = runtime.DevVersion
		t.Setenv(runtime.DevKey, "different")
		if _, err = m.call(t.Context(), s, nil); err == nil || err.Error() != "account_changed" {
			t.Fatal("credential drift")
		}
	})
	t.Run("cancel_one", func(t *testing.T) {
		m, s := sdkFixture(t)
		arrived := make(chan struct{})
		var calls atomic.Int32
		m.transport = sdkRoundTrip(func(r *http.Request) (*http.Response, error) {
			calls.Add(1)
			if r.Header.Get("X-Client-Request-Id") == "req1" {
				close(arrived)
				<-r.Context().Done()
				return nil, r.Context().Err()
			}
			res := sdkResponse(200, strings.NewReader(`{"id":"item","model":"`+runtime.DevModel+`","choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"ok"}}],"usage":{"prompt_tokens":5,"completion_tokens":2}}`))
			res.Header.Set("Content-Type", "application/json")
			return res, nil
		})
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		ended := make(chan runtime.ModelEnd, 1)
		go func() { end, _ := m.call(ctx, s, nil); ended <- end }()
		select {
		case <-arrived:
		case <-time.After(2 * time.Second):
			t.Fatal("not dispatched")
		}
		other := s
		other.RequestID = "other"
		cancel()
		ok, err := m.call(t.Context(), other, nil)
		if end := <-ended; end.State != "canceled" || end.Usage.State != "unknown" || err != nil || ok.Text != "ok" || calls.Load() != 2 {
			t.Fatal("cancellation isolation", end.State, err)
		}
		s.Deadline = time.Now().Add(-time.Second)
		if _, err = m.call(t.Context(), s, nil); err == nil || err.Error() != "total_timeout" || calls.Load() != 2 {
			t.Fatal("expired permit")
		}
	})
}

func testSDKResponses(t *testing.T) {
	m, s := sdkFixture(t)
	s.Purpose, s.OutputMode = "dm.reply", "publish_complete"
	s.AudienceScopeRef, s.ReleaseManifestRef = "audience", "release"
	s.ModelConfigVersion += "+responses-send-v1"
	tool := runtime.TaskActionTool()
	tool.Target = s.AudienceScopeRef
	s.ToolSpecs = []runtime.ToolSpec{tool}
	const item = `{"type":"function_call","id":"fc","call_id":"call1","name":"TaskAction","status":"completed","arguments":"{\"task_description\":\"\",\"actions\":[],\"reply\":\"ok\"}"}`
	const args = `"{\"task_description\":\"\",\"actions\":[],\"reply\":\"ok\"}"`
	const stream = "data: " + `{"type":"response.created","response":{"id":"r","model":"` + runtime.DevModel + `"}}` + "\n\n" +
		"data: " + `{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc","call_id":"call1","name":"TaskAction","arguments":""}}` + "\n\n" +
		"data: " + `{"type":"response.function_call_arguments.delta","output_index":0,"item_id":"fc","delta":` + args + `}` + "\n\n" +
		"data: " + `{"type":"response.function_call_arguments.done","output_index":0,"item_id":"fc","arguments":` + args + `}` + "\n\n" +
		"data: " + `{"type":"response.output_item.done","output_index":0,"item":` + item + `}` + "\n\n" +
		"data: " + `{"type":"response.completed","response":{"id":"r","model":"` + runtime.DevModel + `","status":"completed","output":[` + item + `],"usage":{"input_tokens":90,"input_tokens_details":{"cached_tokens":15},"output_tokens":2}}}` + "\n\n"
	var wires [][]byte
	response := stream
	m.transport = sdkRoundTrip(func(r *http.Request) (*http.Response, error) {
		wire := sdkWire(t, r, responsesEndpoint)
		want, err := encodeResponses(s)
		if err != nil || !bytes.Equal(wire, want) || bytes.Count(wire, []byte(tool.InputSchema)) != 1 ||
			bytes.Count(wire, []byte("runtime_context=")) != 1 || !bytes.Contains(wire, []byte(`"tool_choice":"required"`)) {
			t.Fatal("SDK changed the authorized tool schema, ordering or tail")
		}
		wires = append(wires, wire)
		return sdkResponse(200, strings.NewReader(response)), nil
	})
	for _, tail := range []string{"first", "second"} {
		s.Messages[1].Content = "alpha\n\nruntime_context=" + tail
		end, err := m.call(t.Context(), s, func(runtime.ModelDelta) error { t.Fatal("call emitted as text"); return nil })
		if err != nil || end.Call.Name != tool.Name || end.Call.ID != "call1" || end.Usage.Input != 90 || end.Usage.CachedInput != 15 {
			t.Fatal("SDK tool receipt", err)
		}
	}
	offset := bytes.Index(wires[0], []byte("runtime_context=first"))
	if offset < 0 || !bytes.Equal(wires[0][:offset+16], wires[1][:offset+16]) || bytes.Contains(wires[1], []byte("runtime_context=first")) {
		t.Fatal("unstable prefix")
	}
	t.Log("tool payload bytes, dynamic offset", len(wires[0]), offset)
	s.ToolSpecs[0].Target = "old"
	if m.ValidateModel(s) == nil {
		t.Fatal("stale audience")
	}
	s.ToolSpecs[0] = tool
	s.ToolSpecs[0].Version = "2"
	if m.ValidateModel(s) == nil {
		t.Fatal("unknown tool version")
	}
	s.ToolSpecs[0] = tool
	s.ToolSpecs[0].InputSchema = "{}"
	if m.ValidateModel(s) == nil {
		t.Fatal("stale schema")
	}
	s.ToolSpecs[0] = tool
	s.ToolSpecs[0].Name = "office"
	if m.ValidateModel(s) == nil {
		t.Fatal("business tool in chat")
	}
	s.ToolSpecs[0] = tool
	response = strings.ReplaceAll(stream, "TaskAction", "office")
	end, err := m.call(t.Context(), s, nil)
	if err == nil || err.Error() != "unexpected_tool" || end.Call != (runtime.ToolCall{}) || end.State == "completed" || len(wires) != 3 {
		t.Fatal("unapproved tool received", err)
	}
}
