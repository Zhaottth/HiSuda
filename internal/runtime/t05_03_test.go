package runtime_test

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
)

func TestT0503(t *testing.T) {
	t.Run("contracts", checkFollowUpContracts)
	if os.Getenv("HISUDA_LIVE") != "T05.03" {
		t.Skip("blocked: requires HISUDA_LIVE=T05.03 and a dedicated OpenAI test key")
	}
	t.Run("live_followup_after_tool_stream", func(t *testing.T) {
		t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
		a := runtime.NewAgent(providers.OpenAI{})
		const firstPrompt = "Use the multiply_integers tool once to calculate 12345 times 678. Call it directly with no preamble. Reply with ONLY the exact integer product repeated 10 times separated by spaces, plain digits without commas."
		const followPrompt = "Now answer directly without calling any tool: output the word PARIS repeated exactly 12 times separated by spaces, nothing else."
		const want1 int64 = 12345 * 678

		var mu sync.Mutex
		var queued bool
		byItem := make(map[string]*strings.Builder)
		var itemOrder []string

		start := time.Now()
		ends, err := a.RunAgent(t.Context(), firstPrompt, runtime.TurnContext{}, func(d runtime.ModelDelta) error {
			mu.Lock()
			defer mu.Unlock()
			if !queued {
				queued = true
				// Enqueue follow-up mid-stream: must NOT interrupt the first answer.
				if _, dup, err := a.FollowUp("live-fu-1", followPrompt); err != nil || dup {
					t.Errorf("follow-up enqueue failed: dup=%v err=%v", dup, err)
				}
			}
			b, ok := byItem[d.ItemID]
			if !ok {
				b = &strings.Builder{}
				byItem[d.ItemID] = b
				itemOrder = append(itemOrder, d.ItemID)
			}
			b.WriteString(d.Text)
			return nil
		})
		for i, e := range ends {
			t.Logf("live_followup req=%d request=%s provider=%s completion=%s model=%s state=%s finish=%s usage=%+v call=%s fragments=%d reads=%d elapsed=%s",
				i+1, e.RequestID, e.ProviderRequestID, e.CompletionID, e.Model, e.State, e.FinishReason, e.Usage, e.Call.ID, e.Fragments, e.TextReads, time.Since(start))
		}
		if err != nil || len(ends) != 3 {
			t.Fatalf("expected 3 requests (tool1+ans1 -> natural stop -> direct follow-up), ends=%d err=%v", len(ends), err)
		}
		if !queued || a.FollowUps().Pending() != 0 {
			t.Fatalf("follow-up not queued or not drained: queued=%v pending=%d", queued, a.FollowUps().Pending())
		}
		for i, e := range ends {
			if e.State != "completed" || e.RequestID == "" || e.ProviderRequestID == "" || e.CompletionID == "" || !strings.HasPrefix(e.Model, runtime.DevModel) {
				t.Fatalf("bad live receipt %d: %+v", i, e)
			}
		}
		if ends[0].FinishReason != "tool_calls" || ends[1].FinishReason != "stop" ||
			ends[2].FinishReason != "stop" || ends[2].Call != (runtime.ToolCall{}) {
			t.Fatalf("unexpected finish sequence or forced tool call: %s, %s, %s call=%+v", ends[0].FinishReason, ends[1].FinishReason, ends[2].FinishReason, ends[2].Call)
		}
		exp1 := strings.TrimSpace(strings.Repeat(fmt.Sprintf("%d ", want1), 10))
		exp2 := strings.TrimSpace(strings.Repeat("PARIS ", 12))
		if ends[1].TextReads < 2 || strings.Join(strings.Fields(ends[1].Text), " ") != exp1 {
			t.Fatalf("first answer interrupted or wrong: reads=%d text=%q", ends[1].TextReads, ends[1].Text)
		}
		if ends[2].TextReads < 2 || strings.Join(strings.Fields(ends[2].Text), " ") != exp2 {
			t.Fatalf("follow-up direct answer wrong: reads=%d text=%q", ends[2].TextReads, ends[2].Text)
		}
		if len(itemOrder) != 2 || byItem[itemOrder[0]].String() != ends[1].Text || byItem[itemOrder[1]].String() != ends[2].Text {
			t.Fatalf("streamed items did not match both completed answers: items=%d", len(itemOrder))
		}
		h := a.History()
		if len(h) != 6 || h[0].InputSeq != 1 || h[4].InputSeq != 2 || h[4].InputID != "live-fu-1" || h[5].Message.Content != ends[2].Text {
			t.Fatalf("unexpected history len=%d", len(h))
		}
		var out1 runtime.ToolOutcome
		if json.Unmarshal([]byte(h[2].Message.Content), &out1) != nil || out1.Data == nil || out1.Data.Product != want1 {
			t.Fatalf("tool outcome mismatch: %+v", out1)
		}
		for _, entry := range h {
			if entry.Interrupted {
				t.Fatal("follow-up caused unexpected interruption")
			}
		}
		w := a.Watermarks()
		if w.ReceivedSeq != 2 || w.ProjectedSeq != 2 || w.ProcessedSeq != 2 || len(w.PendingIDs) != 0 {
			t.Fatalf("unexpected watermarks: %+v", w)
		}
	})
}

func TestFollowUpContracts(t *testing.T) {
	checkFollowUpContracts(t)
}

func checkFollowUpContracts(t *testing.T) {
	t.Run("concurrent_followups_keep_acceptance_order", func(t *testing.T) {
		m := &recordModel{}
		a := runtime.NewAgent(m)
		var wg sync.WaitGroup
		for i := range 7 {
			wg.Go(func() {
				if _, dup, err := a.FollowUp(fmt.Sprint(i), "next"); err != nil || dup {
					t.Errorf("follow-up %d: dup=%v err=%v", i, dup, err)
				}
			})
		}
		wg.Wait()
		ends, err := a.RunAgent(t.Context(), "start", runtime.TurnContext{}, nil)
		h := a.History()
		if err != nil || len(ends) != 8 || len(h) != 16 || a.FollowUps().Pending() != 0 {
			t.Fatalf("follow-up count: ends=%d history=%d err=%v", len(ends), len(h), err)
		}
		for seq := 1; seq <= 7; seq++ {
			if got := h[2*seq].InputSeq; got != seq {
				t.Fatalf("follow-up %d has input sequence %d", seq, got)
			}
		}
	})

	t.Run("followup_waits_for_natural_stop_fifo_never_interrupts", func(t *testing.T) {
		m := &steerModel{}
		a := runtime.NewAgent(m)
		m.stream = func(n int, ctx context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
			end := runtime.ModelEnd{ModelReply: runtime.ModelReply{RequestID: s.RequestID, Usage: runtime.Usage{State: "unknown"}}, State: "failed"}
			parts := map[int][]string{
				1: {"first-", "part-", "done"},
				2: {"second-", "done"},
				3: {"third-", "done"},
			}[n]
			for _, p := range parts {
				end.Fragments++
				if err := emit(runtime.ModelDelta{ItemID: fmt.Sprintf("item-%d", n), Text: p, At: time.Now()}); err != nil {
					return end, err
				}
				if ctx.Err() != nil {
					t.Errorf("request %d canceled by follow-up", n)
				}
			}
			end.State = "completed"
			end.FinishReason = "stop"
			end.Text = strings.Join(parts, "")
			return end, nil
		}
		var queued atomic.Bool
		ends, err := a.RunAgent(t.Context(), "q1", runtime.TurnContext{}, func(d runtime.ModelDelta) error {
			if d.ItemID == "item-1" && queued.CompareAndSwap(false, true) {
				if _, dup, err := a.FollowUp("fu-1", "q2"); err != nil || dup {
					t.Errorf("fu-1 enqueue: dup=%v err=%v", dup, err)
				}
				if _, dup, err := a.FollowUp("fu-2", "q3"); err != nil || dup {
					t.Errorf("fu-2 enqueue: dup=%v err=%v", dup, err)
				}
			}
			return nil
		})
		if err != nil || len(ends) != 3 || a.FollowUps().Pending() != 0 {
			t.Fatalf("bad follow-up fifo: ends=%d pending=%d err=%v", len(ends), a.FollowUps().Pending(), err)
		}
		if ends[0].Text != "first-part-done" || ends[1].Text != "second-done" || ends[2].Text != "third-done" {
			t.Fatalf("unexpected follow-up answers: %+v", ends)
		}
		// Shared RunID across natural-stop follow-up continuations, distinct RequestIDs.
		if m.specs[0].RunID != m.specs[1].RunID || m.specs[1].RunID != m.specs[2].RunID ||
			m.specs[0].RequestID == m.specs[1].RequestID || m.specs[1].RequestID == m.specs[2].RequestID {
			t.Fatal("broken run/request identity across follow-ups")
		}
		// Follow-ups are dequeued one at a time at each natural stop.
		if len(m.specs[1].InputIDs) != 2 || len(m.specs[2].InputIDs) != 3 {
			t.Fatalf("follow-ups merged prematurely: req2=%v req3=%v", m.specs[1].InputIDs, m.specs[2].InputIDs)
		}
		h := a.History()
		if len(h) != 6 || h[0].InputSeq != 1 || h[2].InputID != "fu-1" || h[4].InputID != "fu-2" {
			t.Fatalf("unexpected history: %+v", h)
		}
		w := a.Watermarks()
		if w.ReceivedSeq != 3 || w.ProjectedSeq != 3 || w.ProcessedSeq != 3 || len(w.PendingIDs) != 0 {
			t.Fatalf("unexpected watermarks: %+v", w)
		}
	})

	t.Run("followup_does_not_skip_tool_then_continues_with_new_tool", func(t *testing.T) {
		t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
		m := &steerModel{}
		a := runtime.NewAgent(m)
		m.comp = func(n int, ctx context.Context, s runtime.ModelSpec) (runtime.ModelReply, error) {
			switch n {
			case 1:
				// Follow-up arrives before call_1 dispatch: must NOT skip call_1!
				_, _, _ = a.FollowUp("fu-tool", "next compute 4*5")
				return runtime.ModelReply{
					RequestID:    s.RequestID,
					FinishReason: "tool_calls",
					Call:         runtime.ToolCall{ID: "call_1", Name: "multiply_integers", Arguments: `{"a":3,"b":7}`},
				}, nil
			case 2:
				return runtime.ModelReply{RequestID: s.RequestID, FinishReason: "stop", Text: "21"}, nil
			case 3:
				return runtime.ModelReply{
					RequestID:    s.RequestID,
					FinishReason: "tool_calls",
					Call:         runtime.ToolCall{ID: "call_2", Name: "multiply_integers", Arguments: `{"a":4,"b":5}`},
				}, nil
			default:
				return runtime.ModelReply{RequestID: s.RequestID, FinishReason: "stop", Text: "20"}, nil
			}
		}
		ends, err := a.RunAgent(t.Context(), "compute 3*7", runtime.TurnContext{}, nil)
		if err != nil || len(ends) != 4 || ends[1].Text != "21" || ends[3].Text != "20" {
			t.Fatalf("follow-up broke tool loop: ends=%+v err=%v", ends, err)
		}
		h := a.History()
		var out1, out2 runtime.ToolOutcome
		if len(h) != 8 || json.Unmarshal([]byte(h[2].Message.Content), &out1) != nil || !out1.Executed || out1.Data.Product != 21 ||
			h[4].InputID != "fu-tool" || json.Unmarshal([]byte(h[6].Message.Content), &out2) != nil || !out2.Executed || out2.Data.Product != 20 {
			t.Fatalf("unexpected tool+follow-up history: len=%d out1=%+v out2=%+v", len(h), out1, out2)
		}
	})

	t.Run("steering_interrupts_while_followup_waits_for_natural_stop", func(t *testing.T) {
		m := &steerModel{}
		a := runtime.NewAgent(m)
		m.stream = func(n int, ctx context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
			end := runtime.ModelEnd{ModelReply: runtime.ModelReply{RequestID: s.RequestID, Usage: runtime.Usage{State: "unknown"}}, State: "failed"}
			switch n {
			case 1:
				// Delta 1 queues follow-up (no interrupt); Delta 2 triggers steer (immediate interrupt).
				for _, p := range []string{"d1 ", "d2 ", "d3 "} {
					end.Fragments++
					if err := emit(runtime.ModelDelta{ItemID: "r1", Text: p, At: time.Now()}); err != nil {
						end.State = "canceled"
						return end, &runtime.ModelError{Code: "canceled"}
					}
				}
				t.Error("steer did not interrupt stream")
				return end, &runtime.ModelError{Code: "unexpected"}
			case 2:
				end.State, end.FinishReason, end.Text, end.Fragments = "completed", "stop", "steered-B", 1
				return end, nil
			default:
				end.State, end.FinishReason, end.Text, end.Fragments = "completed", "stop", "followup-after-B", 1
				return end, nil
			}
		}
		seen := 0
		ends, err := a.RunAgent(t.Context(), "topic A", runtime.TurnContext{}, func(d runtime.ModelDelta) error {
			if d.ItemID == "r1" {
				seen++
				if seen == 1 {
					// Follow-up must NOT interrupt r1, so delta 2 still arrives.
					_, _, _ = a.FollowUp("fu-after", "summarize afterwards")
				} else if seen == 2 {
					_, _, _ = a.Steer("st-now", "switch to topic B")
				}
			}
			return nil
		})
		if err != nil || len(ends) != 3 || seen != 2 {
			t.Fatalf("broken steer vs follow-up separation: ends=%d seen=%d err=%v", len(ends), seen, err)
		}
		if ends[0].State != "interrupted" || ends[0].Termination != runtime.TerminationSteered ||
			ends[1].Text != "steered-B" || ends[2].Text != "followup-after-B" {
			t.Fatalf("wrong sequence: %+v", ends)
		}
		// Req 2 adopted steering (not follow-up); Req 3 adopted follow-up after natural stop.
		if len(m.specs[1].InputIDs) != 2 || m.specs[1].InputIDs[1] != "st-now" ||
			len(m.specs[2].InputIDs) != 3 || m.specs[2].InputIDs[2] != "fu-after" {
			t.Fatalf("wrong input adoption order: req2=%v req3=%v", m.specs[1].InputIDs, m.specs[2].InputIDs)
		}
	})

	t.Run("cancel_never_restarts_or_dequeues_followup", func(t *testing.T) {
		for _, mode := range []string{"user_cancel", "timeout", "revoked"} {
			t.Run(mode, func(t *testing.T) {
				deadline := time.Now().Add(5 * time.Second)
				if mode == "timeout" {
					deadline = time.Now().Add(20 * time.Millisecond)
				}
				scope := runtime.NewCancellationScope(t.Context(), deadline)
				defer scope.Close()
				m := &steerModel{}
				a := runtime.NewAgent(m)
				m.stream = func(n int, ctx context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
					if n > 1 {
						t.Error("auto-restarted or ran follow-up after cancellation")
					}
					_, _, _ = a.FollowUp("fu-queued", "do this later")
					switch mode {
					case "user_cancel":
						scope.CancelUser()
					case "revoked":
						scope.Revoke()
					case "timeout":
						<-ctx.Done()
					}
					return runtime.ModelEnd{
						ModelReply: runtime.ModelReply{RequestID: s.RequestID, Usage: runtime.Usage{State: "unknown"}},
						State:      "canceled",
					}, &runtime.ModelError{Code: "canceled"}
				}
				ends, err := a.RunAgent(scope.Context(), "work", runtime.TurnContext{}, func(runtime.ModelDelta) error { return nil })
				if err == nil || len(ends) != 1 || a.FollowUps().Pending() != 1 {
					t.Fatalf("mode %s ran follow-up or lost it: ends=%d pending=%d err=%v", mode, len(ends), a.FollowUps().Pending(), err)
				}
				w := a.Watermarks()
				if w.ReceivedSeq != 2 || w.ProjectedSeq != 1 || w.ProcessedSeq != 0 || len(w.PendingIDs) != 2 {
					t.Fatalf("mode %s bad watermarks: %+v", mode, w)
				}
			})
		}
	})

	t.Run("request_limit_and_shared_deadline_bound_followups", func(t *testing.T) {
		// 1. Request cap (8): 4 tool+answer cycles consume 8 requests; 5th follow-up hits request_limit_exceeded without loss.
		t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
		m := &steerModel{}
		a := runtime.NewAgent(m)
		m.comp = func(n int, ctx context.Context, s runtime.ModelSpec) (runtime.ModelReply, error) {
			if n == 1 {
				for i := 1; i <= 4; i++ {
					_, _, _ = a.FollowUp(fmt.Sprintf("fu-%d", i), fmt.Sprintf("step %d", i))
				}
			}
			if n%2 == 1 {
				return runtime.ModelReply{
					RequestID:    s.RequestID,
					FinishReason: "tool_calls",
					Call:         runtime.ToolCall{ID: fmt.Sprintf("call_%d", n), Name: "multiply_integers", Arguments: `{"a":1,"b":2}`},
				}, nil
			}
			return runtime.ModelReply{RequestID: s.RequestID, FinishReason: "stop", Text: fmt.Sprintf("ans-%d", n)}, nil
		}
		ends, err := a.RunAgent(t.Context(), "step 0", runtime.TurnContext{}, nil)
		if err == nil || err.Error() != "request_limit_exceeded" || len(ends) != 8 || a.FollowUps().Pending() != 1 {
			t.Fatalf("request limit failed: ends=%d pending=%d err=%v", len(ends), a.FollowUps().Pending(), err)
		}

		// 2. Shared deadline expiring during turn 1 prevents follow-up from starting.
		t.Setenv("HISUDA_DEV_TOOLS", "")
		scope := runtime.NewCancellationScope(t.Context(), time.Now().Add(25*time.Millisecond))
		defer scope.Close()
		m2 := &steerModel{}
		a2 := runtime.NewAgent(m2)
		m2.comp = func(n int, ctx context.Context, s runtime.ModelSpec) (runtime.ModelReply, error) {
			if n > 1 {
				t.Error("follow-up bypassed shared deadline")
			}
			_, _, _ = a2.FollowUp("fu-late", "too late")
			<-ctx.Done()
			return runtime.ModelReply{RequestID: s.RequestID, FinishReason: "stop", Text: "too late"}, nil
		}
		ends2, err2 := a2.RunAgent(scope.Context(), "first", runtime.TurnContext{}, nil)
		if err2 == nil || !errors.Is(err2, context.DeadlineExceeded) || runtime.TerminationReasonOf(err2) != runtime.TerminationTimeout ||
			len(ends2) != 1 || a2.FollowUps().Pending() != 1 {
			t.Fatalf("deadline did not stop follow-up: ends=%d pending=%d err=%v", len(ends2), a2.FollowUps().Pending(), err2)
		}
	})

	t.Run("cross_queue_dedup_conflict_and_cli_session_cancel", func(t *testing.T) {
		a := runtime.NewAgent(&steerModel{})
		if _, dup, err := a.FollowUp("same-id", "hello"); err != nil || dup {
			t.Fatalf("initial enqueue failed: dup=%v err=%v", dup, err)
		}
		if _, dup, err := a.Steer("same-id", "hello"); err != nil || !dup {
			t.Fatalf("expected cross-queue dedup: dup=%v err=%v", dup, err)
		}
		if _, _, err := a.FollowUp("same-id", "changed"); err == nil || err.Error() != "input_id_conflict" {
			t.Fatalf("expected conflict error, got %v", err)
		}

		// CLI session mode: canceling turn 1 must NOT start line 2.
		scope := runtime.NewCancellationScope(t.Context(), time.Now().Add(5*time.Second))
		defer scope.Close()
		m := &steerModel{}
		m.comp = func(n int, ctx context.Context, s runtime.ModelSpec) (runtime.ModelReply, error) {
			if n > 1 {
				t.Error("CLI session started line 2 after cancel")
			}
			scope.CancelUser()
			return runtime.ModelReply{RequestID: s.RequestID, Usage: runtime.Usage{State: "unknown"}}, &runtime.ModelError{Code: "canceled"}
		}
		var out, errOut bytes.Buffer
		code := runtime.ChatWithContext(scope.Context(), strings.NewReader("line1\nline2\n"), &out, &errOut, m, false, true)
		if code != 1 || out.Len() != 0 || !strings.Contains(errOut.String(), "termination=user_canceled") || len(m.specs) != 1 {
			t.Fatalf("bad CLI cancel behavior: code=%d out=%q err=%q calls=%d", code, out.String(), errOut.String(), len(m.specs))
		}
	})
}
