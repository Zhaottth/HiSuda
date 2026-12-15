package runtime

import (
	"context"
	"encoding/json"
	"errors"
	"sync/atomic"
	"testing"
	"time"
)

type stubToolModel struct {
	calls atomic.Int32
	reply func(int, ModelSpec) (ModelReply, error)
}

func (m *stubToolModel) Complete(ctx context.Context, req *ModelRequest) (ModelReply, error) {
	s, err := req.Claim()
	if err != nil {
		return ModelReply{}, err
	}
	n := int(m.calls.Add(1))
	r, err := m.reply(n, s)
	r.RequestID = s.RequestID
	return r, err
}

func (m *stubToolModel) Stream(context.Context, *ModelRequest, func(ModelDelta) error) (ModelEnd, error) {
	return ModelEnd{State: "failed"}, &ModelError{Code: "unexpected_stream"}
}

func TestT0501ToolInFlightCancelAndUnknown(t *testing.T) {
	t.Run("unverified_external_stop_is_unknown", func(t *testing.T) {
		t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
		scope := NewCancellationScope(t.Context(), time.Now().Add(5*time.Second))
		defer scope.Close()
		started := make(chan struct{})
		release := make(chan struct{})
		defer close(release)

		m := &stubToolModel{reply: func(n int, s ModelSpec) (ModelReply, error) {
			if n > 1 {
				t.Error("sent follow-up request after in-flight tool cancel")
			}
			return ModelReply{
				FinishReason: "tool_calls",
				Call:         ToolCall{ID: "call_stuck", Name: "multiply_integers", Arguments: `{"a":4,"b":5}`},
			}, nil
		}}
		a := NewAgent(m)
		a.toolCancelGrace = 10 * time.Millisecond
		a.tool.spec.Timeout = 500 * time.Millisecond
		a.tool.handle = func(ctx context.Context, p toolPermit) ToolOutcome {
			close(started)
			<-release // simulates hung external I/O ignoring ctx
			return ToolOutcome{Status: "Completed", Data: &product{Product: 20}, Executed: true}
		}

		go func() {
			<-started
			scope.CancelUser()
		}()

		ends, err := a.RunAgent(scope.Context(), "multiply", TurnContext{}, nil)
		if err == nil || len(ends) != 1 || m.calls.Load() != 1 ||
			TerminationReasonOf(err) != TerminationUserCanceled || !errors.Is(err, context.Canceled) {
			t.Fatalf("expected user cancel stop without 2nd request: ends=%d calls=%d err=%v", len(ends), m.calls.Load(), err)
		}
		h := a.History()
		if len(h) != 3 {
			t.Fatalf("expected user+call+unknown result, got %d", len(h))
		}
		var out ToolOutcome
		if json.Unmarshal([]byte(h[2].Message.Content), &out) != nil ||
			out.Status != "Unknown" || out.Code != "canceled" || !out.Executed || out.Data != nil {
			t.Fatalf("must report Unknown when external stop unverified: %+v", out)
		}
	})

	t.Run("tool_timeout_unverified_is_unknown_timeout", func(t *testing.T) {
		release := make(chan struct{})
		defer close(release)
		a := NewAgent(nil)
		a.toolCancelGrace = 10 * time.Millisecond
		a.tool.spec.Timeout = 20 * time.Millisecond
		a.tool.handle = func(ctx context.Context, p toolPermit) ToolOutcome {
			<-release
			return ToolOutcome{Status: "Completed", Data: &product{Product: 6}, Executed: true}
		}
		out := a.executeTool(t.Context(), "run", "req", a.tool.spec, ToolCall{ID: "cid", Name: "multiply_integers", Arguments: `{"a":2,"b":3}`})
		if out.Status != "Unknown" || out.Code != "tool_timeout" || !out.Executed || out.Data != nil {
			t.Fatalf("expected Unknown tool_timeout, got %+v", out)
		}
	})

	t.Run("cooperative_unknown_preserved", func(t *testing.T) {
		scope := NewCancellationScope(t.Context(), time.Now().Add(5*time.Second))
		defer scope.Close()
		started := make(chan struct{})
		a := NewAgent(nil)
		a.tool.spec.Timeout = 500 * time.Millisecond
		a.tool.handle = func(ctx context.Context, p toolPermit) ToolOutcome {
			close(started)
			<-ctx.Done()
			// Handler sent an external call before cancel and truthfully cannot confirm stop.
			return ToolOutcome{Status: "Unknown", Executed: true}
		}
		go func() {
			<-started
			scope.CancelUser()
		}()
		out := a.executeTool(scope.Context(), "run", "req", a.tool.spec, ToolCall{ID: "cid", Name: "multiply_integers", Arguments: `{"a":2,"b":3}`})
		if out.Status != "Unknown" || out.Code != "canceled" || !out.Executed || out.Data != nil {
			t.Fatalf("cooperative Unknown altered: %+v", out)
		}
	})

	t.Run("cooperative_clean_cancel_before_side_effect", func(t *testing.T) {
		scope := NewCancellationScope(t.Context(), time.Now().Add(5*time.Second))
		defer scope.Close()
		started := make(chan struct{})
		a := NewAgent(nil)
		a.tool.spec.Timeout = 500 * time.Millisecond
		a.tool.handle = func(ctx context.Context, p toolPermit) ToolOutcome {
			close(started)
			<-ctx.Done()
			return stoppedTool(reasonFromContext(ctx))
		}
		go func() {
			<-started
			scope.Revoke()
		}()
		out := a.executeTool(scope.Context(), "run", "req", a.tool.spec, ToolCall{ID: "cid", Name: "multiply_integers", Arguments: `{"a":2,"b":3}`})
		if out.Status != "KnownFailure" || out.Code != "revoked" || out.Executed || out.Data != nil {
			t.Fatalf("expected clean revoked KnownFailure, got %+v", out)
		}
	})
}
