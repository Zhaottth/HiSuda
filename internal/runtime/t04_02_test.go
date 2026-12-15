package runtime_test

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
)

func TestT0402(t *testing.T) {
	if os.Getenv("HISUDA_LIVE") != "T04.02" {
		t.Skip("blocked: requires HISUDA_LIVE=T04.02 and a dedicated OpenAI test key")
	}
	t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
	a := runtime.NewAgent(providers.OpenAI{})
	// Require the provider to read fields from the result, not just solve
	// the multiplication by itself. Never provide a call or answer fixture.
	// A single short answer may arrive in one transport read. Require a
	// checkable sequence long enough to observe multiple real arrivals.
	const prompt = "Use the multiply_integers tool once to calculate 78293 times 61037. Call it directly with no preamble. From the returned JSON, print the values of status and executed once, followed by the value of data.product repeated exactly 12 times. Separate all 14 values with spaces. Plain digits without commas. No other text."
	start := time.Now()
	var text strings.Builder
	ends, err := a.RunAgent(t.Context(), prompt, runtime.TurnContext{}, func(d runtime.ModelDelta) error {
		text.WriteString(d.Text)
		return nil
	})
	t.Logf("round trip elapsed=%s", time.Since(start))
	for _, e := range ends {
		t.Logf("request=%s provider=%s completion=%s model=%s state=%s finish=%s usage=%+v call=%s arg_parts=%d fragments=%d reads=%d first=%s last=%s",
			e.RequestID, e.ProviderRequestID, e.CompletionID, e.Model, e.State, e.FinishReason, e.Usage, e.Call.ID, e.Call.ArgumentFragments, e.Fragments, e.TextReads,
			e.First.Format(time.RFC3339Nano), e.Last.Format(time.RFC3339Nano))
	}
	if err != nil || len(ends) != 2 {
		t.Fatalf("requests=%d err=%v", len(ends), err)
	}
	for _, e := range ends {
		if e.State != "completed" || e.RequestID == "" || e.ProviderRequestID == "" || e.CompletionID == "" || !strings.HasPrefix(e.Model, runtime.DevModel) || e.Call.Continuation != "" {
			t.Fatal("invalid provider evidence")
		}
	}
	first, last := ends[0], ends[1]
	h := a.History()
	if len(h) != 4 || first.RequestID == last.RequestID || first.ProviderRequestID == last.ProviderRequestID ||
		first.FinishReason != "tool_calls" || first.Call.Name != "multiply_integers" || first.Call.ID == "" || first.Call.ArgumentFragments < 1 ||
		h[1].Message.Call != first.Call || h[2].Message.ToolCallID != first.Call.ID || h[2].Message.Role != "tool" ||
		h[1].RequestID != first.RequestID || h[2].RequestID != first.RequestID || h[3].RequestID != last.RequestID {
		t.Fatal("missing native call/result pair")
	}
	var result runtime.ToolOutcome
	const want int64 = 78293 * 61037
	if json.Unmarshal([]byte(h[2].Message.Content), &result) != nil || !result.Executed || result.Status != "Completed" || result.Data == nil || result.Data.Product != want {
		t.Fatal("incorrect native result")
	}
	expected := "Completed true" + strings.Repeat(fmt.Sprintf(" %d", want), 12)
	if last.FinishReason != "stop" || last.Text != text.String() || last.TextReads < 2 || strings.Join(strings.Fields(last.Text), " ") != expected {
		t.Fatal("missing streamed result fields")
	}
	t.Logf("native call/result pairs=1 product=%d final fields verified", want)
}

// Script only the transport for fault injection. Calculations and request
// projections use the production registry and single RunAgent loop.
type toolTransport struct {
	runtime.ModelInterface
	specs []runtime.ModelSpec
	reply func(int) (runtime.ModelReply, error)
}

func (m *toolTransport) Complete(ctx context.Context, req *runtime.ModelRequest) (runtime.ModelReply, error) {
	s, err := req.Claim()
	if err != nil {
		return runtime.ModelReply{}, err
	}
	m.specs = append(m.specs, s)
	r, err := m.reply(len(m.specs))
	r.RequestID = s.RequestID
	return r, err
}

func TestToolLoop(t *testing.T) {
	t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
	for _, tc := range []struct {
		name, tool, args, code string
		entries, requests      int
	}{
		{"valid", "multiply_integers", `{"a":3,"b":7}`, "Completed", 4, 2},
		{"denied", "unknown", `{}`, "Denied", 4, 2},
		{"invalid", "multiply_integers", `{"a":1}`, "KnownFailure", 4, 2},
		{"partial", "multiply_integers", `{"a":1`, "invalid_response", 1, 1},
		{"truncated", "multiply_integers", `{"a":1`, "truncated", 1, 1},
		{"interrupted", "multiply_integers", `{"a":3,"b":7}`, "interrupted", 1, 1},
		{"repeat", "multiply_integers", `{"a":3,"b":7}`, "tool_limit_exceeded", 3, 2},
		{"answerFailed", "multiply_integers", `{"a":3,"b":7}`, "upstream_error", 3, 2},
		{"canceled", "multiply_integers", `{"a":3,"b":7}`, "context canceled", 3, 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			m := &toolTransport{reply: func(n int) (runtime.ModelReply, error) {
				if n > 2 {
					t.Fatal("request limit bypassed")
				}
				call := runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "call_1", Name: tc.tool, Arguments: tc.args}}
				if n == 2 {
					if tc.name == "answerFailed" {
						return runtime.ModelReply{}, &runtime.ModelError{Code: "upstream_error"}
					}
					if tc.name == "repeat" {
						return call, nil
					}
					return runtime.ModelReply{FinishReason: "stop", Text: "answer"}, nil
				}
				switch tc.name {
				case "interrupted":
					return call, &runtime.ModelError{Code: "interrupted"}
				case "truncated":
					call.FinishReason = "length"
				case "canceled":
					cancel()
				}
				return call, nil
			}}
			a := runtime.NewAgent(m)
			ends, err := a.RunAgent(ctx, "multiply", runtime.TurnContext{}, nil)
			h := a.History()
			if len(h) != tc.entries || len(ends) != tc.requests || len(m.specs) != tc.requests {
				t.Fatal("wrong calls/history")
			}
			if tc.entries == 4 {
				if err != nil {
					t.Fatal(err)
				}
			} else if err == nil || err.Error() != tc.code {
				t.Fatalf("want %s got %v", tc.code, err)
			}
			if len(h) < 3 {
				return
			}
			var result runtime.ToolOutcome
			if json.Unmarshal([]byte(h[2].Message.Content), &result) != nil || h[2].RequestID != h[1].RequestID || h[2].Message.ToolCallID != "call_1" {
				t.Fatal("broken pair")
			}
			if tc.name == "canceled" {
				if result.Executed || result.Code != "canceled" {
					t.Fatal("called after cancellation")
				}
				return
			}
			if tc.entries == 4 && result.Status != tc.code {
				t.Fatalf("wrong outcome %+v", result)
			}
			if result.Status == "Completed" && (result.Data == nil || result.Data.Product != 21) {
				t.Fatal("invalid product")
			}
			first, next := m.specs[0], m.specs[1]
			if len(first.ToolSpecs) != 1 || len(next.ToolSpecs) != 1 || first.ToolSpecs[0] != next.ToolSpecs[0] ||
				first.RunID != next.RunID || first.RootID != next.RootID || first.RequestID == next.RequestID || first.Deadline != next.Deadline ||
				first.InputIDs[0] != next.InputIDs[0] || next.OutputMode != "tool_result_answer" ||
				len(next.Messages) != 5 || next.Messages[2].Content != "multiply" || next.Messages[3].Call != h[1].Message.Call ||
				!strings.HasPrefix(next.Messages[4].Content, h[2].Message.Content+"\n\nruntime_context=") {
				t.Fatal("bad continuation")
			}
		})
	}
}

func TestToolHistory(t *testing.T) {
	t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
	m := &toolTransport{reply: func(n int) (runtime.ModelReply, error) {
		if n == 1 {
			return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "cid", Name: "multiply_integers", Arguments: `{"a":1,"b":2}`, Continuation: "opaque"}}, nil
		}
		return runtime.ModelReply{FinishReason: "stop", Text: "ok"}, nil
	}}
	a := runtime.NewAgent(m)
	data := runtime.TurnContext{Recall: []runtime.RecallItem{{Text: "ephemeral", Source: "source"}}}
	ends, err := a.RunAgent(t.Context(), "first", data, nil)
	if err != nil || len(ends) != 2 || ends[0].Call.Continuation != "" || m.specs[1].Messages[3].Call.Continuation != "opaque" {
		t.Fatal("lost or exposed immediate continuation")
	}
	if _, err := a.RunAgent(t.Context(), "second", runtime.TurnContext{}, nil); err != nil {
		t.Fatal(err)
	}
	msgs := m.specs[2].Messages
	if len(msgs) != 7 || msgs[3].Call.ID != "cid" || msgs[4].ToolCallID != "cid" || msgs[5].Content != "ok" {
		t.Fatal("incomplete history")
	}
	for i, msg := range msgs {
		if msg.Call.Continuation != "" || strings.Contains(msg.Content, "ephemeral") || strings.Contains(msg.Content, "runtime_context=") != (i == len(msgs)-1) {
			t.Fatal("stale tail or continuation")
		}
	}
	t.Setenv("HISUDA_DEV_TOOLS", "")
	plain := runtime.NewAgent(m)
	if _, err := plain.RunAgent(t.Context(), "plain", runtime.TurnContext{}, nil); err != nil || len(m.specs[3].ToolSpecs) != 0 || len(m.specs[3].Messages) != 3 {
		t.Fatal("tool or history leaked to plain session")
	}
}
