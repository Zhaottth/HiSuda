package runtime

import (
	"context"
	"encoding/json"
	"sync/atomic"
	"testing"
	"time"
)

func TestT0502InFlightToolProtectedAndRevokeImmediate(t *testing.T) {
	t.Run("normal_steer_does_not_kill_in_flight_tool", func(t *testing.T) {
		t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
		toolStarted := make(chan struct{})
		steerDone := make(chan struct{})
		var toolCtxCanceled atomic.Bool
		var specs []ModelSpec

		m := &stubToolModel{reply: func(n int, s ModelSpec) (ModelReply, error) {
			specs = append(specs, s)
			switch n {
			case 1:
				return ModelReply{
					FinishReason: "tool_calls",
					Call:         ToolCall{ID: "call_1", Name: "multiply_integers", Arguments: `{"a":3,"b":7}`, Continuation: "enc_1"},
				}, nil
			case 2:
				// Model adopts steering correction at the safe boundary after call_1 finished.
				return ModelReply{
					FinishReason: "tool_calls",
					Call:         ToolCall{ID: "call_2", Name: "multiply_integers", Arguments: `{"a":6,"b":7}`, Continuation: "enc_2"},
				}, nil
			default:
				return ModelReply{FinishReason: "stop", Text: "first=21 corrected=42"}, nil
			}
		}}
		a := NewAgent(m)
		a.tool.spec.Timeout = 2 * time.Second
		realHandle := a.tool.handle
		var callCount atomic.Int32
		a.tool.handle = func(ctx context.Context, p toolPermit) ToolOutcome {
			if callCount.Add(1) == 1 {
				close(toolStarted)
				<-steerDone
				if ctx.Err() != nil {
					toolCtxCanceled.Store(true)
				}
			}
			return realHandle(ctx, p)
		}

		go func() {
			<-toolStarted
			if _, dup, err := a.Steer("steer-during-tool", "keep 3*7 and also compute 6*7"); err != nil || dup {
				t.Errorf("steer failed: dup=%v err=%v", dup, err)
			}
			close(steerDone)
		}()

		ends, err := a.RunAgent(t.Context(), "compute 3*7", TurnContext{}, nil)
		if err != nil || len(ends) != 3 || toolCtxCanceled.Load() {
			t.Fatalf("in-flight tool was disturbed: ends=%d canceled=%v err=%v", len(ends), toolCtxCanceled.Load(), err)
		}
		h := a.History()
		if len(h) != 7 {
			t.Fatalf("expected 7 entries, got %d", len(h))
		}
		var out1, out2 ToolOutcome
		if json.Unmarshal([]byte(h[2].Message.Content), &out1) != nil || !out1.Executed || out1.Data == nil || out1.Data.Product != 21 ||
			h[1].Message.Call.ID != "call_1" || h[2].Message.ToolCallID != "call_1" {
			t.Fatalf("in-flight call_1 lost or broken: %+v", out1)
		}
		if h[3].InputID != "steer-during-tool" || h[3].InputSeq != 2 {
			t.Fatalf("steering not adopted at safe point: %+v", h[3])
		}
		if json.Unmarshal([]byte(h[5].Message.Content), &out2) != nil || !out2.Executed || out2.Data == nil || out2.Data.Product != 42 ||
			h[4].Message.Call.ID != "call_2" || h[5].Message.ToolCallID != "call_2" {
			t.Fatalf("steered call_2 broken: %+v", out2)
		}
		// Continuation from before steering must not leak into request 2.
		for _, msg := range specs[1].Messages {
			if msg.Call.Continuation != "" {
				t.Fatalf("stale continuation leaked across steering boundary: %+v", msg)
			}
		}
		if specs[1].OutputMode != "text" || specs[2].OutputMode != "tool_result_answer" ||
			specs[2].Messages[len(specs[2].Messages)-2].Call.Continuation != "enc_2" {
			t.Fatalf("wrong output mode or continuation on req2/req3: %s / %s", specs[1].OutputMode, specs[2].OutputMode)
		}
		w := a.Watermarks()
		if w.ReceivedSeq != 2 || w.ProjectedSeq != 2 || w.ProcessedSeq != 2 || len(w.PendingIDs) != 0 {
			t.Fatalf("bad watermarks: %+v", w)
		}
	})

	t.Run("explicit_revocation_does_not_wait_for_safepoint", func(t *testing.T) {
		t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
		scope := NewCancellationScope(t.Context(), time.Now().Add(5*time.Second))
		defer scope.Close()
		started := make(chan struct{})
		sawCancel := make(chan struct{})

		m := &stubToolModel{reply: func(n int, s ModelSpec) (ModelReply, error) {
			return ModelReply{
				FinishReason: "tool_calls",
				Call:         ToolCall{ID: "call_rev", Name: "multiply_integers", Arguments: `{"a":2,"b":2}`},
			}, nil
		}}
		a := NewAgent(m)
		a.tool.spec.Timeout = 2 * time.Second
		a.tool.handle = func(ctx context.Context, p toolPermit) ToolOutcome {
			close(started)
			<-ctx.Done()
			close(sawCancel)
			return stoppedTool(reasonFromContext(ctx))
		}
		go func() {
			<-started
			scope.Revoke()
		}()
		ends, err := a.RunAgent(scope.Context(), "compute", TurnContext{}, nil)
		<-sawCancel
		if err == nil || len(ends) != 1 || m.calls.Load() != 1 || TerminationReasonOf(err) != TerminationRevoked {
			t.Fatalf("revocation waited for safe point or failed: ends=%d calls=%d err=%v", len(ends), m.calls.Load(), err)
		}
	})
}
