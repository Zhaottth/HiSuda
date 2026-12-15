package runtime_test

import (
	"context"
	"encoding/json"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
)

func TestT0502(t *testing.T) {
	t.Run("contracts", checkSteeringContracts)
	if os.Getenv("HISUDA_LIVE") != "T05.02" {
		t.Skip("blocked: requires HISUDA_LIVE=T05.02 and a dedicated OpenAI test key")
	}
	t.Run("live_plain_text_steer", func(t *testing.T) {
		a := runtime.NewAgent(providers.OpenAI{})
		const initial = "List every integer from 1 through 200 in ascending order separated by spaces. Output only the numbers."
		const steer = "Stop counting immediately. Instead output the single word PINEAPPLE repeated exactly 15 times separated by spaces, nothing else."
		var mu sync.Mutex
		var firstTurnParts []string
		var secondTurnParts []string
		var steered bool
		var firstItem string
		var leakedAfterSteer int
		start := time.Now()
		ends, err := a.RunAgent(t.Context(), initial, runtime.TurnContext{}, func(d runtime.ModelDelta) error {
			mu.Lock()
			defer mu.Unlock()
			if !steered {
				if firstItem == "" {
					firstItem = d.ItemID
				}
				firstTurnParts = append(firstTurnParts, d.Text)
				if len(firstTurnParts) >= 2 {
					steered = true
					if _, dup, err := a.Steer("live-steer-1", steer); err != nil || dup {
						t.Errorf("steer failed: dup=%v err=%v", dup, err)
					}
				}
				return nil
			}
			if d.ItemID == firstItem {
				leakedAfterSteer++
				return nil
			}
			secondTurnParts = append(secondTurnParts, d.Text)
			return nil
		})
		for i, e := range ends {
			t.Logf("live_steer req=%d request=%s provider=%s completion=%s model=%s state=%s termination=%s finish=%s usage=%+v fragments=%d reads=%d elapsed=%s",
				i+1, e.RequestID, e.ProviderRequestID, e.CompletionID, e.Model, e.State, e.Termination, e.FinishReason, e.Usage, e.Fragments, e.TextReads, time.Since(start))
		}
		if err != nil || len(ends) != 2 {
			t.Fatalf("expected 2 requests (interrupted + re-answered), ends=%d err=%v", len(ends), err)
		}
		first, second := ends[0], ends[1]
		if first.State != "interrupted" || first.Termination != runtime.TerminationSteered ||
			first.ProviderRequestID == "" || first.CompletionID == "" || first.Fragments < 2 ||
			first.FinishReason != "" || first.Text != strings.Join(firstTurnParts, "") ||
			leakedAfterSteer != 0 || strings.Contains(first.Text, "200") {
			t.Fatalf("invalid interrupted first stream: %+v leaked=%d", first, leakedAfterSteer)
		}
		want := strings.TrimSpace(strings.Repeat("PINEAPPLE ", 15))
		if second.State != "completed" || second.FinishReason != "stop" ||
			second.ProviderRequestID == "" || second.ProviderRequestID == first.ProviderRequestID ||
			second.TextReads < 2 || strings.Join(strings.Fields(second.Text), " ") != want ||
			strings.Join(secondTurnParts, "") != second.Text {
			t.Fatalf("invalid steered re-answer: %+v got=%q", second, second.Text)
		}
		h := a.History()
		if len(h) != 4 || h[0].InputSeq != 1 || !h[1].Interrupted || h[1].Message.Content != first.Text ||
			h[2].InputSeq != 2 || h[2].InputID != "live-steer-1" || h[3].Interrupted || h[3].Message.Content != second.Text {
			t.Fatalf("invalid steered history: %+v", h)
		}
		w := a.Watermarks()
		if w.ReceivedSeq != 2 || w.ProjectedSeq != 2 || w.ProcessedSeq != 2 || len(w.PendingIDs) != 0 {
			t.Fatalf("invalid watermarks: %+v", w)
		}
	})
}

func TestSteeringContracts(t *testing.T) {
	checkSteeringContracts(t)
}

type steerModel struct {
	mu     sync.Mutex
	specs  []runtime.ModelSpec
	stream func(int, context.Context, runtime.ModelSpec, func(runtime.ModelDelta) error) (runtime.ModelEnd, error)
	comp   func(int, context.Context, runtime.ModelSpec) (runtime.ModelReply, error)
}

func (m *steerModel) Stream(ctx context.Context, req *runtime.ModelRequest, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
	s, err := req.Claim()
	if err != nil {
		return runtime.ModelEnd{State: "failed"}, err
	}
	m.mu.Lock()
	m.specs = append(m.specs, s)
	n := len(m.specs)
	m.mu.Unlock()
	return m.stream(n, ctx, s, emit)
}

func (m *steerModel) Complete(ctx context.Context, req *runtime.ModelRequest) (runtime.ModelReply, error) {
	s, err := req.Claim()
	if err != nil {
		return runtime.ModelReply{}, err
	}
	m.mu.Lock()
	m.specs = append(m.specs, s)
	n := len(m.specs)
	m.mu.Unlock()
	return m.comp(n, ctx, s)
}

func checkSteeringContracts(t *testing.T) {
	t.Run("stream_seal_preserves_answer_and_adopts_steer", func(t *testing.T) {
		m := &steerModel{}
		a := runtime.NewAgent(m)
		m.stream = func(n int, ctx context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
			text := "second"
			if n == 1 {
				text = "first"
			}
			end := runtime.ModelEnd{ModelReply: runtime.ModelReply{RequestID: s.RequestID, FinishReason: "stop", Text: text}, State: "completed"}
			if err := emit(runtime.ModelDelta{ItemID: s.RequestID, Text: text}); err != nil {
				t.Fatal(err)
			}
			if n == 1 {
				// The adapter has sealed the result, but RunAgent has not received it yet.
				if _, dup, err := a.Steer("late", "more"); err != nil || dup {
					t.Fatalf("steering failed: dup=%v err=%v", dup, err)
				}
			}
			return end, nil
		}
		ends, err := a.RunAgent(t.Context(), "initial", runtime.TurnContext{}, func(runtime.ModelDelta) error { return nil })
		h := a.History()
		if err != nil || len(ends) != 2 || ends[0].State != "completed" || ends[0].Termination != runtime.TerminationNone ||
			len(h) != 4 || h[1].Interrupted || h[1].Message.Content != "first" || h[2].InputID != "late" ||
			h[3].Message.Content != "second" || a.Watermarks().ProcessedSeq != 2 {
			t.Fatalf("stream seal: ends=%d history=%d err=%v", len(ends), len(h), err)
		}
	})

	t.Run("direct_and_concurrent_steering_keep_acceptance_order", func(t *testing.T) {
		m := &recordModel{}
		a := runtime.NewAgent(m)
		start := make(chan struct{})
		var wg sync.WaitGroup
		for _, id := range []string{"a", "b", "c", "d", "e", "f"} {
			wg.Go(func() {
				<-start
				if _, dup, err := a.Steer(id, "update"); err != nil || dup {
					t.Errorf("steer %s: dup=%v err=%v", id, dup, err)
				}
			})
		}
		close(start)
		_, err := a.RunAgent(t.Context(), "initial", runtime.TurnContext{}, nil)
		wg.Wait()
		if err != nil {
			t.Fatal(err)
		}
		if _, err := a.RunAgent(t.Context(), "final", runtime.TurnContext{}, nil); err != nil {
			t.Fatal(err)
		}
		count := 0
		for _, entry := range a.History() {
			if entry.InputID != "" {
				count++
				if entry.InputSeq != count {
					t.Fatalf("input %d has sequence %d", count, entry.InputSeq)
				}
			}
		}
		if count != 8 || a.Watermarks().ProcessedSeq != 8 {
			t.Fatalf("inputs=%d processed=%d", count, a.Watermarks().ProcessedSeq)
		}
	})

	t.Run("plain_text_immediate_interrupt_and_reanswer", func(t *testing.T) {
		var afterInterrupt atomic.Int32
		var steered atomic.Bool
		m := &steerModel{}
		a := runtime.NewAgent(m)
		m.stream = func(n int, ctx context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
			end := runtime.ModelEnd{ModelReply: runtime.ModelReply{RequestID: s.RequestID, Usage: runtime.Usage{State: "unknown"}}, State: "failed"}
			if n == 1 {
				for _, part := range []string{"alpha ", "beta ", "gamma "} {
					end.Fragments++
					if err := emit(runtime.ModelDelta{ItemID: "r1", Text: part, At: time.Now()}); err != nil {
						end.State = "canceled"
						return end, &runtime.ModelError{Code: "canceled"}
					}
				}
				t.Error("first stream was not interrupted")
				return end, &runtime.ModelError{Code: "unexpected"}
			}
			for _, part := range []string{"new ", "answer"} {
				end.Fragments++
				if err := emit(runtime.ModelDelta{ItemID: "r2", Text: part, At: time.Now()}); err != nil {
					return end, err
				}
			}
			end.State = "completed"
			end.FinishReason = "stop"
			end.Text = "new answer"
			return end, nil
		}
		var received []string
		ends, err := a.RunAgent(t.Context(), "original", runtime.TurnContext{}, func(d runtime.ModelDelta) error {
			if d.ItemID == "r1" && steered.Load() {
				afterInterrupt.Add(1)
			}
			received = append(received, d.Text)
			if d.ItemID == "r1" && len(received) == 2 {
				steered.Store(true)
				item, dup, err := a.Steer("s1", "change topic")
				if err != nil || dup || item.Seq != 2 {
					t.Errorf("steer failed: %+v dup=%v err=%v", item, dup, err)
				}
			}
			return nil
		})
		if err != nil || len(ends) != 2 || afterInterrupt.Load() != 0 {
			t.Fatalf("bad steer flow: ends=%d after=%d err=%v", len(ends), afterInterrupt.Load(), err)
		}
		if ends[0].State != "interrupted" || ends[0].Termination != runtime.TerminationSteered ||
			ends[0].Text != "alpha beta " || ends[0].Fragments != 2 ||
			ends[1].State != "completed" || ends[1].Text != "new answer" {
			t.Fatalf("bad receipts: %+v", ends)
		}
		h := a.History()
		if len(h) != 4 || h[0].InputSeq != 1 || !h[1].Interrupted || h[1].Message.Content != "alpha beta " ||
			h[2].InputID != "s1" || h[2].InputSeq != 2 || h[3].Interrupted || h[3].Message.Content != "new answer" {
			t.Fatalf("bad history: %+v", h)
		}
		// Second request must carry both inputs in order and must not replay interrupted partial as completed assistant turn.
		if len(m.specs[1].InputIDs) != 2 || m.specs[1].InputIDs[1] != "s1" || len(m.specs[1].Messages) != 4 ||
			m.specs[1].Messages[2].Content != "original" || !strings.HasPrefix(m.specs[1].Messages[3].Content, "change topic\n\nruntime_context=") {
			t.Fatalf("bad re-answer projection: %+v", m.specs[1].Messages)
		}
		w := a.Watermarks()
		if w.ReceivedSeq != 2 || w.ProjectedSeq != 2 || w.ProcessedSeq != 2 || len(w.PendingIDs) != 0 {
			t.Fatalf("bad watermarks: %+v", w)
		}
	})

	t.Run("empty_draft_interrupt_leaves_no_partial_bubble", func(t *testing.T) {
		started := make(chan struct{})
		m := &steerModel{}
		a := runtime.NewAgent(m)
		m.stream = func(n int, ctx context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
			if n == 1 {
				close(started)
				<-ctx.Done()
				return runtime.ModelEnd{ModelReply: runtime.ModelReply{RequestID: s.RequestID, Usage: runtime.Usage{State: "unknown"}}, State: "canceled"}, &runtime.ModelError{Code: "canceled"}
			}
			return runtime.ModelEnd{ModelReply: runtime.ModelReply{RequestID: s.RequestID, FinishReason: "stop", Text: "fresh"}, State: "completed"}, nil
		}
		go func() {
			<-started
			_, _, _ = a.Steer("s-empty", "never mind")
		}()
		ends, err := a.RunAgent(t.Context(), "slow", runtime.TurnContext{}, func(runtime.ModelDelta) error { return nil })
		if err != nil || len(ends) != 2 || ends[0].State != "interrupted" || ends[0].Text != "" || ends[0].Fragments != 0 {
			t.Fatalf("bad empty interrupt: %+v err=%v", ends, err)
		}
		h := a.History()
		if len(h) != 3 || h[0].InputSeq != 1 || h[1].InputID != "s-empty" || h[2].Message.Content != "fresh" {
			t.Fatalf("empty draft created bogus bubble: %+v", h)
		}
	})

	t.Run("dedup_conflict_and_unprocessed_watermarks", func(t *testing.T) {
		m := &steerModel{}
		a := runtime.NewAgent(m)
		m.stream = func(n int, ctx context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
			if n == 1 {
				// First call triggers steering, then duplicate ID must not interrupt second call.
				_ = emit(runtime.ModelDelta{ItemID: "r1", Text: "part", At: time.Now()})
				return runtime.ModelEnd{ModelReply: runtime.ModelReply{RequestID: s.RequestID}, State: "canceled"}, &runtime.ModelError{Code: "canceled"}
			}
			// Inject duplicate and conflicting steer while request 2 is streaming: neither may interrupt.
			if _, dup, err := a.Steer("dup-id", "corrected"); err != nil || !dup {
				t.Errorf("expected dedup hit, got dup=%v err=%v", dup, err)
			}
			if _, _, err := a.Steer("dup-id", "different"); err == nil || err.Error() != "input_id_conflict" {
				t.Errorf("expected conflict error, got %v", err)
			}
			if _, _, err := a.Steer("bad", "   "); err == nil || err.Error() != "invalid_input" {
				t.Errorf("expected invalid_input, got %v", err)
			}
			if ctx.Err() != nil {
				t.Error("duplicate or invalid steer interrupted active stream")
			}
			return runtime.ModelEnd{ModelReply: runtime.ModelReply{RequestID: s.RequestID, Usage: runtime.Usage{State: "unknown"}}, State: "failed"}, &runtime.ModelError{Code: "upstream_error"}
		}
		ends, err := a.RunAgent(t.Context(), "q1", runtime.TurnContext{}, func(d runtime.ModelDelta) error {
			if d.ItemID == "r1" {
				_, _, _ = a.Steer("dup-id", "corrected")
			}
			return nil
		})
		if err == nil || err.Error() != "upstream_error" || len(ends) != 2 {
			t.Fatalf("expected upstream_error on 2nd req, ends=%d err=%v", len(ends), err)
		}
		// Inputs were received and projected, but never processed because request 2 failed.
		w := a.Watermarks()
		if w.ReceivedSeq != 2 || w.ProjectedSeq != 2 || w.ProcessedSeq != 0 || len(w.PendingIDs) != 2 {
			t.Fatalf("failed answer falsely advanced processed watermark: %+v", w)
		}
	})

	t.Run("seal_race_preserves_completed_answer_and_adopts_steer", func(t *testing.T) {
		m := &steerModel{}
		a := runtime.NewAgent(m)
		m.comp = func(n int, ctx context.Context, s runtime.ModelSpec) (runtime.ModelReply, error) {
			if n == 1 {
				// Simulate steer arriving right as reply 1 seals normally.
				_, _, _ = a.Steer("late-steer", "also add details")
				return runtime.ModelReply{RequestID: s.RequestID, FinishReason: "stop", Text: "first complete"}, nil
			}
			return runtime.ModelReply{RequestID: s.RequestID, FinishReason: "stop", Text: "added details"}, nil
		}
		ends, err := a.RunAgent(t.Context(), "initial", runtime.TurnContext{}, nil)
		if err != nil || len(ends) != 2 || ends[0].State != "completed" || ends[0].Text != "first complete" ||
			ends[1].State != "completed" || ends[1].Text != "added details" {
			t.Fatalf("seal race rolled back completed reply or lost steer: %+v err=%v", ends, err)
		}
		h := a.History()
		if len(h) != 4 || h[1].Interrupted || h[1].Message.Content != "first complete" ||
			h[2].InputID != "late-steer" || h[3].Message.Content != "added details" {
			t.Fatalf("bad seal race history: %+v", h)
		}
		w := a.Watermarks()
		if w.ReceivedSeq != 2 || w.ProjectedSeq != 2 || w.ProcessedSeq != 2 || len(w.PendingIDs) != 0 {
			t.Fatalf("bad seal race watermarks: %+v", w)
		}
	})

	t.Run("undispatched_tool_skipped_and_replaced_by_steering", func(t *testing.T) {
		t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
		m := &steerModel{}
		a := runtime.NewAgent(m)
		m.comp = func(n int, ctx context.Context, s runtime.ModelSpec) (runtime.ModelReply, error) {
			switch n {
			case 1:
				// Steering arrives while tool call 1 is finishing, before dispatch.
				_, _, _ = a.Steer("fix-args", "actually multiply 4 by 5 instead")
				return runtime.ModelReply{
					RequestID:    s.RequestID,
					FinishReason: "tool_calls",
					Call:         runtime.ToolCall{ID: "call_old", Name: "multiply_integers", Arguments: `{"a":2,"b":3}`},
				}, nil
			case 2:
				return runtime.ModelReply{
					RequestID:    s.RequestID,
					FinishReason: "tool_calls",
					Call:         runtime.ToolCall{ID: "call_new", Name: "multiply_integers", Arguments: `{"a":4,"b":5}`},
				}, nil
			default:
				return runtime.ModelReply{RequestID: s.RequestID, FinishReason: "stop", Text: "20"}, nil
			}
		}
		ends, err := a.RunAgent(t.Context(), "multiply 2 by 3", runtime.TurnContext{}, nil)
		if err != nil || len(ends) != 3 || ends[2].Text != "20" {
			t.Fatalf("failed pre-dispatch steer replacement: ends=%+v err=%v", ends, err)
		}
		h := a.History()
		if len(h) != 7 {
			t.Fatalf("expected user + skipped(call,result) + steer + executed(call,result) + answer, got %d", len(h))
		}
		var skipped, executed runtime.ToolOutcome
		if json.Unmarshal([]byte(h[2].Message.Content), &skipped) != nil || skipped.Executed || skipped.Code != "skipped" || h[2].Message.ToolCallID != "call_old" {
			t.Fatalf("old undispatched call was not skipped cleanly: %+v", skipped)
		}
		if json.Unmarshal([]byte(h[5].Message.Content), &executed) != nil || !executed.Executed || executed.Status != "Completed" || executed.Data == nil || executed.Data.Product != 20 || h[5].Message.ToolCallID != "call_new" {
			t.Fatalf("corrected call did not execute: %+v", executed)
		}
		if m.specs[1].OutputMode != "text" || m.specs[2].OutputMode != "tool_result_answer" {
			t.Fatalf("wrong output modes: %s / %s", m.specs[1].OutputMode, m.specs[2].OutputMode)
		}
	})

	t.Run("tool_capable_plain_text_stream_still_interrupts", func(t *testing.T) {
		t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
		m := &steerModel{}
		a := runtime.NewAgent(m)
		var afterSteer atomic.Int32
		var steered atomic.Bool
		m.stream = func(n int, ctx context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
			end := runtime.ModelEnd{ModelReply: runtime.ModelReply{RequestID: s.RequestID, Usage: runtime.Usage{State: "unknown"}}, State: "failed"}
			if n == 1 {
				for _, part := range []string{"long ", "prose ", "tail"} {
					end.Fragments++
					if err := emit(runtime.ModelDelta{ItemID: "t1", Text: part, At: time.Now()}); err != nil {
						end.State = "canceled"
						return end, &runtime.ModelError{Code: "canceled"}
					}
				}
				t.Error("tool-capable plain text stream was not interrupted")
				return end, &runtime.ModelError{Code: "unexpected"}
			}
			end.State = "completed"
			end.FinishReason = "stop"
			end.Text = "concise"
			end.Fragments = 1
			return end, nil
		}
		ends, err := a.RunAgent(t.Context(), "write essay", runtime.TurnContext{}, func(d runtime.ModelDelta) error {
			if d.ItemID == "t1" {
				if steered.Load() {
					afterSteer.Add(1)
					return nil
				}
				steered.Store(true)
				_, _, _ = a.Steer("s-short", "just say concise")
			}
			return nil
		})
		if err != nil || len(ends) != 2 || afterSteer.Load() != 0 ||
			ends[0].State != "interrupted" || ends[0].Termination != runtime.TerminationSteered ||
			ends[1].State != "completed" || ends[1].Text != "concise" {
			t.Fatalf("bad tool-mode plain-text interrupt: ends=%+v after=%d err=%v", ends, afterSteer.Load(), err)
		}
	})
}
