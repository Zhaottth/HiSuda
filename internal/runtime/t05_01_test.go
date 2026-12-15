package runtime_test

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
)

func TestT0501(t *testing.T) {
	t.Run("scope", checkCancellationScope)
	t.Run("stream_and_tool_cancel", checkCancelContracts)
	if os.Getenv("HISUDA_LIVE") != "T05.01" {
		t.Skip("blocked: requires HISUDA_LIVE=T05.01 and a dedicated OpenAI test key")
	}
	t.Run("live_user_cancel", func(t *testing.T) {
		a := runtime.NewAgent(providers.OpenAI{})
		scope := runtime.NewCancellationScope(t.Context(), time.Now().Add(45*time.Second))
		defer scope.Close()
		const prompt = "List every integer from 1 through 200 in ascending order separated by spaces. Output only the numbers."
		var mu sync.Mutex
		var chunks []string
		var canceledAt int
		var afterCancel int
		start := time.Now()
		ends, err := a.RunAgent(scope.Context(), prompt, runtime.TurnContext{}, func(d runtime.ModelDelta) error {
			mu.Lock()
			defer mu.Unlock()
			if canceledAt > 0 {
				afterCancel++
				return nil
			}
			chunks = append(chunks, d.Text)
			if len(chunks) >= 2 {
				canceledAt = len(chunks)
				scope.CancelUser()
			}
			return nil
		})
		for _, e := range ends {
			t.Logf("live_user_cancel request=%s provider=%s completion=%s model=%s state=%s termination=%s finish=%s usage=%+v fragments=%d reads=%d elapsed=%s",
				e.RequestID, e.ProviderRequestID, e.CompletionID, e.Model, e.State, e.Termination, e.FinishReason, e.Usage, e.Fragments, e.TextReads, time.Since(start))
		}
		if err == nil || len(ends) != 1 || !errors.Is(err, context.Canceled) ||
			runtime.TerminationReasonOf(err) != runtime.TerminationUserCanceled ||
			scope.Reason() != runtime.TerminationUserCanceled {
			t.Fatalf("expected user cancellation, ends=%d reason=%s err=%v", len(ends), scope.Reason(), err)
		}
		e := ends[0]
		if e.State != "canceled" || e.Termination != runtime.TerminationUserCanceled ||
			e.RequestID == "" || e.ProviderRequestID == "" || e.CompletionID == "" ||
			e.Fragments < 2 || e.FinishReason != "" || e.Usage.State != "unknown" {
			t.Fatalf("unexpected canceled receipt: %+v", e)
		}
		if afterCancel != 0 || strings.Contains(strings.Join(chunks, ""), "200") || len(a.History()) != 1 {
			t.Fatalf("stream continued or corrupted history: afterCancel=%d history=%d", afterCancel, len(a.History()))
		}
	})
	t.Run("live_timeout", func(t *testing.T) {
		a := runtime.NewAgent(providers.OpenAI{})
		scope := runtime.NewCancellationScope(t.Context(), time.Now().Add(900*time.Millisecond))
		defer scope.Close()
		const prompt = "List every integer from 1 through 200 in ascending order separated by spaces. Output only the numbers."
		start := time.Now()
		ends, err := a.RunAgent(scope.Context(), prompt, runtime.TurnContext{}, func(runtime.ModelDelta) error { return nil })
		for _, e := range ends {
			t.Logf("live_timeout request=%s provider=%s completion=%s model=%s state=%s termination=%s finish=%s usage=%+v fragments=%d elapsed=%s",
				e.RequestID, e.ProviderRequestID, e.CompletionID, e.Model, e.State, e.Termination, e.FinishReason, e.Usage, e.Fragments, time.Since(start))
		}
		if err == nil || len(ends) != 1 || !errors.Is(err, context.DeadlineExceeded) ||
			runtime.TerminationReasonOf(err) != runtime.TerminationTimeout ||
			scope.Reason() != runtime.TerminationTimeout ||
			runtime.TerminationReasonOf(err) == runtime.TerminationUserCanceled {
			t.Fatalf("expected distinct timeout, ends=%d reason=%s err=%v", len(ends), scope.Reason(), err)
		}
		e := ends[0]
		if e.State != "canceled" || e.Termination != runtime.TerminationTimeout ||
			e.RequestID == "" || e.Usage.State != "unknown" || len(a.History()) != 1 {
			t.Fatalf("unexpected timeout receipt: %+v history=%d", e, len(a.History()))
		}
	})
}

func TestCancelContracts(t *testing.T) {
	t.Run("scope", checkCancellationScope)
	t.Run("contracts", checkCancelContracts)
}

func checkCancellationScope(t *testing.T) {
	normal := runtime.NewCancellationScope(t.Context(), time.Now().Add(time.Second))
	if normal.Reason() != runtime.TerminationNone || normal.Err() != nil {
		t.Fatal("active scope reported termination")
	}
	normal.Close()
	if normal.Reason() != runtime.TerminationNone || normal.Err() != nil {
		t.Fatal("clean close misreported cancellation")
	}
	normal.CancelUser()
	if normal.Reason() != runtime.TerminationNone {
		t.Fatal("cancel mutated closed scope")
	}

	user := runtime.NewCancellationScope(t.Context(), time.Now().Add(time.Second))
	child := user.Child(time.Now().Add(5 * time.Second))
	defer child.Close()
	user.CancelUser()
	user.Revoke()
	if user.Reason() != runtime.TerminationUserCanceled || child.Reason() != runtime.TerminationUserCanceled ||
		!errors.Is(user.Err(), context.Canceled) || errors.Is(user.Err(), context.DeadlineExceeded) ||
		runtime.TerminationReasonOf(child.Err()) != runtime.TerminationUserCanceled {
		t.Fatalf("broken user cancel propagation: parent=%s child=%s", user.Reason(), child.Reason())
	}
	user.Close()
	if user.Reason() != runtime.TerminationUserCanceled {
		t.Fatal("close erased termination reason")
	}

	revoked := runtime.NewCancellationScope(t.Context(), time.Now().Add(time.Second))
	revChild := revoked.Child(time.Now().Add(5 * time.Second))
	defer revChild.Close()
	revoked.Revoke()
	if revoked.Reason() != runtime.TerminationRevoked || revChild.Reason() != runtime.TerminationRevoked ||
		runtime.TerminationReasonOf(revChild.Err()) != runtime.TerminationRevoked {
		t.Fatalf("broken revocation propagation: %s / %s", revoked.Reason(), revChild.Reason())
	}
	revoked.Close()

	timedOut := runtime.NewCancellationScope(t.Context(), time.Now().Add(15*time.Millisecond))
	<-timedOut.Context().Done()
	timedOut.CancelUser()
	if timedOut.Reason() != runtime.TerminationTimeout || !errors.Is(timedOut.Err(), context.DeadlineExceeded) ||
		errors.Is(timedOut.Err(), context.Canceled) || runtime.TerminationReasonOf(timedOut.Err()) != runtime.TerminationTimeout {
		t.Fatalf("timeout not distinct from user cancel: %s %v", timedOut.Reason(), timedOut.Err())
	}
	timedOut.Close()

	// Concurrent cancel vs revoke must resolve deterministically with no race.
	racer := runtime.NewCancellationScope(t.Context(), time.Now().Add(time.Second))
	var wg sync.WaitGroup
	wg.Add(2)
	go func() { defer wg.Done(); racer.CancelUser() }()
	go func() { defer wg.Done(); racer.Revoke() }()
	wg.Wait()
	r := racer.Reason()
	if r != runtime.TerminationUserCanceled && r != runtime.TerminationRevoked {
		t.Fatalf("unexpected concurrent reason: %s", r)
	}
	racer.Close()
}

type cancelModel struct {
	stream   func(context.Context, runtime.ModelSpec, func(runtime.ModelDelta) error) (runtime.ModelEnd, error)
	complete func(context.Context, runtime.ModelSpec) (runtime.ModelReply, error)
	calls    atomic.Int32
}

func (m *cancelModel) Stream(ctx context.Context, req *runtime.ModelRequest, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
	s, err := req.Claim()
	if err != nil {
		return runtime.ModelEnd{State: "failed"}, err
	}
	m.calls.Add(1)
	if m.stream != nil {
		return m.stream(ctx, s, emit)
	}
	return runtime.ModelEnd{ModelReply: runtime.ModelReply{RequestID: s.RequestID, FinishReason: "stop", Text: "ok"}, State: "completed"}, nil
}

func (m *cancelModel) Complete(ctx context.Context, req *runtime.ModelRequest) (runtime.ModelReply, error) {
	s, err := req.Claim()
	if err != nil {
		return runtime.ModelReply{}, err
	}
	m.calls.Add(1)
	if m.complete != nil {
		return m.complete(ctx, s)
	}
	return runtime.ModelReply{RequestID: s.RequestID, FinishReason: "stop", Text: "ok"}, nil
}

func checkCancelContracts(t *testing.T) {
	t.Run("stream_seal_cannot_mask_revocation", func(t *testing.T) {
		t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
		scope := runtime.NewCancellationScope(t.Context(), time.Time{})
		defer scope.Close()
		m := &cancelModel{stream: func(ctx context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
			scope.Revoke()
			return runtime.ModelEnd{State: "completed", ModelReply: runtime.ModelReply{
				RequestID: s.RequestID, FinishReason: "tool_calls",
				Call: runtime.ToolCall{ID: "sealed", Name: "multiply_integers", Arguments: `{"a":3,"b":7}`},
			}}, nil
		}}
		a := runtime.NewAgent(m)
		ends, err := a.RunAgent(scope.Context(), "multiply", runtime.TurnContext{}, func(runtime.ModelDelta) error { return nil })
		h := a.History()
		var result runtime.ToolOutcome
		if runtime.TerminationReasonOf(err) != runtime.TerminationRevoked || len(ends) != 1 || m.calls.Load() != 1 ||
			len(h) != 3 || h[1].Message.Call.ID != "sealed" || h[2].Message.ToolCallID != "sealed" ||
			json.Unmarshal([]byte(h[2].Message.Content), &result) != nil || result.Executed || result.Code != "revoked" {
			t.Fatalf("revoked tool: ends=%d history=%d err=%v result=%+v", len(ends), len(h), err, result)
		}
	})

	// 1. Pre-canceled scope must not record input or dispatch model.
	t.Run("pre_canceled", func(t *testing.T) {
		m := &cancelModel{}
		a := runtime.NewAgent(m)
		scope := runtime.NewCancellationScope(t.Context(), time.Now().Add(time.Second))
		scope.CancelUser()
		ends, err := a.RunAgent(scope.Context(), "hi", runtime.TurnContext{}, nil)
		if err == nil || len(ends) != 0 || m.calls.Load() != 0 || len(a.History()) != 0 ||
			runtime.TerminationReasonOf(err) != runtime.TerminationUserCanceled {
			t.Fatalf("dispatched on pre-canceled scope: ends=%d calls=%d err=%v", len(ends), m.calls.Load(), err)
		}
	})

	// 2. Mid-stream cancel stops forwarding deltas and suppresses any follow-up call.
	t.Run("mid_stream_user_cancel", func(t *testing.T) {
		scope := runtime.NewCancellationScope(t.Context(), time.Now().Add(5*time.Second))
		defer scope.Close()
		var emitted []string
		m := &cancelModel{stream: func(ctx context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
			end := runtime.ModelEnd{ModelReply: runtime.ModelReply{RequestID: s.RequestID, Usage: runtime.Usage{State: "unknown"}}, State: "failed"}
			for _, part := range []string{"one ", "two ", "three "} {
				if err := emit(runtime.ModelDelta{ItemID: "i", Text: part, At: time.Now()}); err != nil {
					end.State = "canceled"
					return end, &runtime.ModelError{Code: "canceled"}
				}
				end.Fragments++
			}
			end.State = "completed"
			end.FinishReason = "stop"
			end.Text = "one two three "
			return end, nil
		}}
		a := runtime.NewAgent(m)
		ends, err := a.RunAgent(scope.Context(), "count", runtime.TurnContext{}, func(d runtime.ModelDelta) error {
			emitted = append(emitted, d.Text)
			if len(emitted) == 2 {
				scope.CancelUser()
			}
			return nil
		})
		if err == nil || len(ends) != 1 || m.calls.Load() != 1 || len(emitted) != 2 ||
			ends[0].State != "canceled" || ends[0].Termination != runtime.TerminationUserCanceled ||
			ends[0].Usage.State != "unknown" || runtime.TerminationReasonOf(err) != runtime.TerminationUserCanceled ||
			len(a.History()) != 1 {
			t.Fatalf("bad mid-stream cancel: ends=%+v emitted=%v err=%v", ends, emitted, err)
		}
	})

	// 3. Timeout during in-flight request is distinguishable from user cancellation.
	t.Run("in_flight_timeout", func(t *testing.T) {
		m := &cancelModel{stream: func(ctx context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
			<-ctx.Done()
			return runtime.ModelEnd{
				ModelReply: runtime.ModelReply{RequestID: s.RequestID, Usage: runtime.Usage{State: "unknown"}},
				State:      "canceled",
			}, &runtime.ModelError{Code: "total_timeout"}
		}}
		scope := runtime.NewCancellationScope(t.Context(), time.Now().Add(20*time.Millisecond))
		defer scope.Close()
		a := runtime.NewAgent(m)
		ends, err := a.RunAgent(scope.Context(), "slow", runtime.TurnContext{}, func(runtime.ModelDelta) error { return nil })
		if err == nil || len(ends) != 1 || ends[0].State != "canceled" ||
			ends[0].Termination != runtime.TerminationTimeout ||
			runtime.TerminationReasonOf(err) != runtime.TerminationTimeout ||
			!errors.Is(err, context.DeadlineExceeded) || errors.Is(err, context.Canceled) {
			t.Fatalf("bad timeout result: ends=%+v err=%v", ends, err)
		}
	})

	// 4. Misbehaving provider ignoring cancellation cannot smuggle a fake success.
	t.Run("never_swallow_cancel", func(t *testing.T) {
		scope := runtime.NewCancellationScope(t.Context(), time.Now().Add(5*time.Second))
		defer scope.Close()
		m := &cancelModel{complete: func(ctx context.Context, s runtime.ModelSpec) (runtime.ModelReply, error) {
			scope.CancelUser()
			return runtime.ModelReply{RequestID: s.RequestID, FinishReason: "stop", Text: "pretend ok"}, nil
		}}
		a := runtime.NewAgent(m)
		ends, err := a.RunAgent(scope.Context(), "hi", runtime.TurnContext{}, nil)
		if err == nil || len(ends) != 1 || ends[0].State != "canceled" ||
			ends[0].Termination != runtime.TerminationUserCanceled || len(a.History()) != 1 {
			t.Fatalf("cancellation swallowed: ends=%+v hist=%d err=%v", ends, len(a.History()), err)
		}
	})

	// 5. CLI returns non-zero on cancellation and prints no fake answer.
	t.Run("cli_cancel_exit", func(t *testing.T) {
		m := &cancelModel{stream: func(ctx context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
			return runtime.ModelEnd{
				ModelReply: runtime.ModelReply{RequestID: s.RequestID, Usage: runtime.Usage{State: "unknown"}},
				State:      "canceled",
			}, &runtime.ModelError{Code: "canceled"}
		}}
		var out, errOut bytes.Buffer
		code := runtime.Chat(strings.NewReader("hello\n"), &out, &errOut, m, true, false)
		if code != 1 || out.Len() != 0 || !strings.Contains(errOut.String(), "state=canceled") {
			t.Fatalf("unexpected cli cancel output: code=%d out=%q err=%q", code, out.String(), errOut.String())
		}
	})
}

func TestToolCancelUnknown(t *testing.T) {
	// Exercise whitebox unknown-stop path via RunAgent with a revoked/canceled tool.
	t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
	scope := runtime.NewCancellationScope(t.Context(), time.Now().Add(5*time.Second))
	defer scope.Close()
	m := &cancelModel{complete: func(ctx context.Context, s runtime.ModelSpec) (runtime.ModelReply, error) {
		scope.Revoke()
		return runtime.ModelReply{
			RequestID:    s.RequestID,
			FinishReason: "tool_calls",
			Call:         runtime.ToolCall{ID: "call_revoked", Name: "multiply_integers", Arguments: `{"a":2,"b":3}`},
		}, nil
	}}
	a := runtime.NewAgent(m)
	ends, err := a.RunAgent(scope.Context(), "multiply", runtime.TurnContext{}, nil)
	if err == nil || len(ends) != 1 || m.calls.Load() != 1 ||
		runtime.TerminationReasonOf(err) != runtime.TerminationRevoked {
		t.Fatalf("revocation bypassed: ends=%d calls=%d err=%v", len(ends), m.calls.Load(), err)
	}
	h := a.History()
	if len(h) != 3 {
		t.Fatalf("expected paired tool outcome in history, got %d", len(h))
	}
	var outcome runtime.ToolOutcome
	if json.Unmarshal([]byte(h[2].Message.Content), &outcome) != nil || outcome.Executed ||
		outcome.Status != "KnownFailure" || outcome.Code != "revoked" {
		t.Fatalf("unexpected revoked outcome: %+v", outcome)
	}
}
