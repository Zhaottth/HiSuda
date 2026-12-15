package runtime

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"slices"
	"strings"
	"testing"
	"time"
)

// The parent waits for a committed database fact, never for a sleep.
func historyCrashChild(t *testing.T) {
	stage := os.Getenv("HISUDA_CRASH_STAGE")
	if stage == "" {
		t.Fatal("missing crash stage")
	}
	a := testAgent(t, &dbProtocol{})
	if _, _, e := a.steering.enqueue(stage, "synthetic", "direct"); e != nil {
		t.Fatal(e)
	}
	if stage == "gap" {
		if _, _, e := a.FollowUp("later", "second"); e != nil {
			t.Fatal(e)
		}
		if _, _, e := a.Steer("interrupt", "third"); e != nil {
			t.Fatal(e)
		}
	}
	if stage != "accept" {
		a.drainSteering()
		req := newRequest(newID(), newID(), nil, nil)
		if e := a.project(req, TurnContext{}); e != nil {
			t.Fatal(e)
		}
		id := req.spec.RequestID
		if e := a.store.record(fact{Kind: "control", Request: id, State: "request_started", Inputs: req.spec.InputIDs}); e != nil {
			t.Fatal(e)
		}
		switch stage {
		case "gap":
			if e := a.store.record(fact{Kind: "model_response", Request: id, State: "completed", Message: &Message{Role: "assistant", Content: "done"}}); e != nil {
				t.Fatal(e)
			}
		case "paired", "orphan":
			call := ToolCall{ID: "calc", Name: "multiply_integers", Arguments: `{"a":7,"b":6}`}
			if e := a.store.record(fact{Kind: "tool_call", Request: id, Call: call.ID, Message: &Message{Role: "assistant", Call: call}}); e != nil {
				t.Fatal(e)
			}
			if stage == "paired" {
				outcome := a.executeTool(t.Context(), req.spec.RunID, id, a.tool.spec, call)
				if outcome.Status != "Completed" || !outcome.Executed || outcome.Data.Product != 42 {
					t.Fatal("native tool")
				}
				body, err := json.Marshal(outcome)
				if err != nil {
					t.Fatal(err)
				}
				if e := a.store.record(fact{Kind: "tool_result", Request: id, Call: call.ID, Message: &Message{Role: "tool", ToolCallID: call.ID, Content: string(body)}}); e != nil {
					t.Fatal(e)
				}
			}
		}
	}
	fmt.Println("commit-confirmed")
	<-t.Context().Done()
}

func crashAfter(t *testing.T, stage string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestT0603$")
	cmd.Env = append(os.Environ(), "HISUDA_CRASH_STAGE="+stage)
	out, e := cmd.StdoutPipe()
	if e != nil {
		t.Fatal(e)
	}
	if e = cmd.Start(); e != nil {
		t.Fatal(e)
	}
	line, e := bufio.NewReader(out).ReadString('\n')
	if e != nil || line != "commit-confirmed\n" {
		cancel()
		t.Fatal("commit barrier failed", line, e, cmd.Wait())
	}
	if e = cmd.Process.Kill(); e != nil {
		t.Fatal(e)
	}
	var killed *exec.ExitError
	if !errors.As(cmd.Wait(), &killed) || ctx.Err() != nil || killed.ProcessState.Exited() {
		t.Fatal("no forced termination")
	}
	expireOwner(t)
	t.Log("killed after", stage)
}

func rejectedHistory(t *testing.T, want string) {
	t.Helper()
	cfg, e := ReadDevConfig("../../deploy/dev.toml")
	if e != nil {
		t.Fatal(e)
	}
	m := &dbProtocol{}
	a, e := openAgent(t.Context(), cfg.Database, m)
	if e == nil {
		a.store.close()
		t.Fatal("invalid history accepted", want)
	}
	if !strings.Contains(e.Error(), want) || m.calls != 0 {
		t.Fatal("unexpected rejection", want, e)
	}
}

func TestT0603(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	if os.Getenv("HISUDA_CRASH_STAGE") != "" {
		historyCrashChild(t)
		return
	}
	t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
	ctx := t.Context()
	m := &dbProtocol{}
	start := testAgent(t, m)
	base := start.Watermarks().ReceivedSeq
	start.store.close()
	for _, stage := range []string{"accept", "gap", "paired"} {
		crashAfter(t, stage)
		a := testAgent(t, m)
		w := a.Watermarks()
		if stage == "gap" {
			if w.ReceivedSeq != base+4 || w.ProjectedSeq != base+2 || w.ProcessedSeq != base+2 || !slices.Equal(w.PendingIDs, []string{"later"}) || !slices.Contains(w.ProcessedIDs, "interrupt") {
				t.Fatal("lost hole", w)
			}
		} else if !slices.Equal(w.PendingIDs, []string{stage}) {
			t.Fatal("pending", w)
		}
		if stage == "paired" && !a.postTool {
			t.Fatal("missing result")
		}
		if _, e := a.RunAgent(ctx, "unrelated", TurnContext{}, nil); e == nil {
			t.Fatal("skipped pending input")
		}
		before := m.calls
		if _, e := a.resume(ctx, nil); e != nil || m.calls != before+1 {
			t.Fatal("resume", e)
		}
		if _, e := a.resume(ctx, nil); e == nil || m.calls != before+1 {
			t.Fatal("duplicate resume")
		}
		if a.Watermarks().ProcessedSeq != w.ReceivedSeq {
			t.Fatal("gap not closed")
		}
		a.store.close()
	}
	if ownerSQL(t, `select count(*) from run.history_entries where entry_key='input/later'`) != "1" {
		t.Fatal("duplicate follow-up")
	}
	a := testAgent(t, m)
	var ids []string
	for _, entry := range a.History() {
		if entry.InputID != "" {
			ids = append(ids, entry.InputID)
		}
	}
	if !slices.Equal(ids[base:], []string{"accept", "gap", "interrupt", "later", "paired"}) {
		t.Fatal("incorrect order", ids)
	}
	if _, _, e := a.steering.enqueue("stale", "synthetic", "direct"); e != nil {
		t.Fatal(e)
	}
	ownerSQL(t, "update run.sessions set writer_epoch=writer_epoch+1 where kind='main'")
	if e := a.store.step("renew"); e == nil || !strings.Contains(e.Error(), "HS002") || m.calls != 3 {
		t.Fatal("stale writer", e)
	}
	a.store.close()
	expireOwner(t)
	lost := testAgent(t, m)
	lost.store.pool.Close()
	if err := lost.store.step("renew"); err == nil || m.calls != 3 {
		t.Fatal("disconnected write accepted")
	}
	lost.store.close()
	ownerSQL(t, "update app.tenant_members set state='revoked', revoked_at=now()")
	rejectedHistory(t, "open_main")
	ownerSQL(t, "update app.tenant_members set state='active', revoked_at=null")
	ownerSQL(t, `update run.sessions set input_watermarks=jsonb_set(input_watermarks,'{received}','0') where kind='main'`)
	rejectedHistory(t, "watermark_invalid")
	ownerSQL(t, `update run.sessions set input_watermarks=jsonb_set(input_watermarks,'{received}',to_jsonb((select count(*) from run.history_entries where entry_kind='user_input'))) where kind='main'`)
	ownerSQL(t, `update run.history_entries set body_hash=repeat('0',64) where entry_key='input/accept'`)
	rejectedHistory(t, "history_corrupt")
	ownerSQL(t, `update run.history_entries set body_hash=encode(sha256(convert_to(body::text,'UTF8')),'hex') where entry_key='input/accept'`)
	ownerSQL(t, `update run.history_entries set parent_entry_id=null where entry_kind='tool_result'`)
	rejectedHistory(t, "orphan_tool_result")
	ownerSQL(t, `update run.history_entries h set parent_entry_id=c.id from run.history_entries c where c.session_id=h.session_id and c.entry_kind='tool_call' and h.entry_kind='tool_result' and c.request_id=h.request_id and c.call_id=h.call_id`)
	crashAfter(t, "orphan")
	rejectedHistory(t, "tool_result_missing")
	// Remove only the injected final call in this disposable fixture, leaving
	// the earlier request-start fact to exercise the ambiguous dispatch boundary.
	ownerSQL(t, `begin;
 delete from run.history_entries where seq=(select max(seq) from run.history_entries);
 update run.sessions set next_seq=next_seq-1,revision=revision-1,context_projection=jsonb_set(context_projection,'{through_seq}',to_jsonb(next_seq-2)) where kind='main';
 commit;`)
	rejectedHistory(t, "request_outcome_unknown")
}
