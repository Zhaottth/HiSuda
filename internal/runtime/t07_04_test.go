package runtime

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func controlCLI(t *testing.T, flag, id string) string {
	t.Helper()
	cmd := exec.CommandContext(t.Context(), filepath.Join(os.Getenv("HISUDA_TEST_DIR"), "hisuda"), "cancel", "--config", "../../deploy/dev.toml", flag, id)
	cmd.Env = append(os.Environ(), DevKey+"=")
	start := time.Now()
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatal(err, string(out))
	}
	t.Logf("control %s %s %s", flag, time.Since(start), out)
	return strings.TrimSpace(string(out))
}
func liveControl(t *testing.T) {
	exe := filepath.Join(os.Getenv("HISUDA_TEST_DIR"), "hisuda")
	for i := 0; i < 2; i++ {
		ctx, cancel := context.WithTimeout(t.Context(), 48*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, exe, "chat", "--config", "../../deploy/dev.toml", "--stream", fmt.Sprintf("--input-id=stop%d", i))
		cmd.Stdin = strings.NewReader("Write every integer from 1 through 210 in order, separated by spaces. No introduction or ellipsis.\n")
		var meta bytes.Buffer
		cmd.Stderr = &meta
		out, e := cmd.StdoutPipe()
		if e != nil {
			t.Fatal(e)
		}
		start := time.Now()
		if e = cmd.Start(); e != nil {
			t.Fatal(e)
		}
		first := make([]byte, 1)
		if _, e = io.ReadFull(out, first); e != nil {
			_ = cmd.Wait()
			t.Fatal(e, meta.String())
		}
		if i == 0 {
			root := ownerSQL(t, "select root_id from run.runs where state='active'")
			if !strings.Contains(controlCLI(t, "--root", root), "outcome_unknown") {
				t.Fatal("expected uncertainty")
			}
		} else if e = cmd.Process.Kill(); e != nil {
			t.Fatal(e)
		}
		_, _ = io.Copy(io.Discard, out)
		e = cmd.Wait()
		t.Logf("elapsed=%s metadata=%s", time.Since(start), meta.String())
		if e == nil || ctx.Err() != nil {
			t.Fatal("control failed")
		}
		if i == 1 {
			expireOwner(t)
			ownerSQL(t, "update run.effects set dispatch_until=now() where state='dispatching'")
		}
		restart := exec.CommandContext(t.Context(), exe, "chat", "--config", "../../deploy/dev.toml", "--resume")
		restart.Env = append(os.Environ(), DevKey+"=")
		result, e := restart.CombinedOutput()
		want := []string{"nothing_pending", "request_outcome_unknown"}[i]
		if e == nil || !strings.Contains(string(result), want) {
			t.Fatalf("resume %s %v", result, e)
		}
		t.Log(want, ownerSQL(t, "select operation_key||' '||state from run.effects order by created_at"))
	}
	if ownerSQL(t, "select count(*) from run.effects where state='unknown'") != "2" {
		t.Fatal("lost effects")
	}
}
func TestT0704(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	if os.Getenv("HISUDA_SIGNAL_CHILD") == "1" {
		cfg, e := ReadDevConfig("../../deploy/dev.toml")
		if e != nil {
			t.Fatal(e)
		}
		model := &delayedModel{started: make(chan struct{}), release: make(chan struct{})}
		go func() { <-model.started; fmt.Println("inflight") }()
		if code := ChatSession(t.Context(), strings.NewReader("ctrl c\n"), io.Discard, io.Discard, model, false, false, cfg.Database, "ctrl", false); code != 1 {
			t.Fatal(code)
		}
		return
	}
	if os.Getenv("HISUDA_LIVE") == "T07.04" {
		liveControl(t)
		return
	}
	ctx := t.Context()
	ownerSQL(t, siblingSQL)
	delay := &delayedModel{started: make(chan struct{}), release: make(chan struct{})}
	a := testAgent(t, delay)
	defer a.store.close()
	cfg, err := ReadDevConfig("../../deploy/dev.toml")
	if err != nil {
		t.Fatal(err)
	}
	cfg.Database.DevBot = "second"
	other, err := openAgent(ctx, cfg.Database, &dbProtocol{})
	if err != nil {
		t.Fatal(err)
	}
	defer other.store.close()
	if _, _, err = other.steering.enqueue("independent", "independent", "direct"); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { _, e := a.RunAgent(ctx, "stop me", TurnContext{}, nil); done <- e }()
	select {
	case <-delay.started:
	case e := <-done:
		t.Fatal(e)
	case <-time.After(time.Second * 3):
		t.Fatal("no start")
	}
	run, root := a.store.run, a.store.root
	if !strings.Contains(controlCLI(t, "--run", run), "unknown") {
		t.Fatal("unconfirmed stop")
	}
	select {
	case e := <-done:
		if TerminationReasonOf(e) != TerminationUserCanceled {
			t.Fatal("cancellation", e)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("lost cancellation")
	}
	if ownerSQL(t, "select cancel_epoch from run.root_scopes where id='"+root+"'") != "0" {
		t.Fatal("wrong scope")
	}
	if e := other.store.step("renew"); e != nil {
		t.Fatal(e)
	}
	if _, err = StopWork(ctx, cfg.Database, root, true); err == nil {
		t.Fatal("wrong bot")
	}
	for range 2 {
		controlCLI(t, "--root", root)
	}
	if ownerSQL(t, "select cancel_epoch from run.root_scopes where id='"+root+"'") != "1" {
		t.Fatal("non-idempotent")
	}
	if ownerSQL(t, "select count(*) from run.effects where state='unknown' and dispatch_evidence->'events' @> '[{\"phase\":\"late\"}]'") != "1" {
		t.Fatal("lost late observation")
	}
	if e := other.store.step("renew"); e != nil {
		t.Fatal(e)
	}
	fresh := testAgent(t, &dbProtocol{})
	defer fresh.store.close()
	if _, err = fresh.resume(ctx, nil); err == nil || err.Error() != "nothing_pending" {
		t.Fatal("revived", err)
	}
	if _, err = fresh.RunAgent(ctx, "new goal", TurnContext{}, nil); err != nil {
		t.Fatal(err)
	}
	reopened := testAgent(t, &dbProtocol{})
	defer reopened.store.close()
	testUndispatched(t)
	testLateTool(t)
	testInterrupt(t)
	if reopened.needsResume {
		t.Fatal("old cancellation lost")
	}
}

func testInterrupt(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 8*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestT0704$")
	cmd.Env = append(os.Environ(), "HISUDA_SIGNAL_CHILD=1")
	out, e := cmd.StdoutPipe()
	if e != nil {
		t.Fatal(e)
	}
	if e = cmd.Start(); e != nil {
		t.Fatal(e)
	}
	b := make([]byte, len("inflight\n"))
	if _, e = io.ReadFull(out, b); e != nil || string(b) != "inflight\n" {
		cancel()
		_ = cmd.Wait()
		t.Fatal(e, string(b))
	}
	if e = cmd.Process.Signal(os.Interrupt); e != nil {
		t.Fatal(e)
	}
	if e = cmd.Wait(); e != nil {
		t.Fatal(e)
	}
	if ownerSQL(t, "select count(*) from run.runs r join run.root_scopes g on g.id=r.root_id join run.events e on e.id=g.origin_event_id where e.dedupe_key='ctrl' and g.cancel_epoch=0 and r.state='cancelled'") != "1" {
		t.Fatal("Ctrl+C scope")
	}
	t.Log("SIGINT stops the selected Run only")
}
func testLateTool(t *testing.T) {
	t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
	a := testAgent(t, &dbProtocol{tool: true})
	defer a.store.close()
	started, release := make(chan struct{}), make(chan struct{})
	a.toolCancelGrace = 5 * time.Millisecond
	a.tool.handle = func(ctx context.Context, p toolPermit) ToolOutcome {
		close(started)
		<-release
		return ToolOutcome{Status: "Completed", Executed: true, Data: &product{Product: 42}}
	}
	done := make(chan error, 1)
	go func() { _, e := a.RunAgent(t.Context(), "late", TurnContext{}, nil); done <- e }()
	select {
	case <-started:
	case e := <-done:
		t.Fatal(e)
	case <-time.After(3 * time.Second):
		t.Fatal("tool not started")
	}
	controlCLI(t, "--root", a.store.root)
	err := <-done
	close(release)
	if TerminationReasonOf(err) != TerminationUserCanceled {
		t.Fatal(err)
	}
	a.store.late.Wait()
	if ownerSQL(t, `select count(*) from run.effects where kind='tool' and state='unknown' and dispatch_evidence->'events' @> '[{"phase":"late","proof":{"tool":{"status":"Completed"}}}]'`) != "1" {
		t.Fatal("late tool receipt lost")
	}
}

func testUndispatched(t *testing.T) {
	t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
	m := &dbProtocol{tool: true}
	a := testAgent(t, m)
	ctx := t.Context()
	if _, _, err := a.steering.enqueue("unsent", "calculate", "direct"); err != nil {
		t.Fatal(err)
	}
	a.drainSteering()
	req, _ := NewDevRequest("calculate")
	req.spec.RunID, req.spec.RootID = a.store.run, a.store.root
	if err := a.project(req, TurnContext{}); err != nil {
		t.Fatal(err)
	}
	x, e := a.store.startModel(ctx, req)
	if e != nil {
		t.Fatal(e)
	}
	end, e := m.Complete(ctx, req)
	if e != nil {
		t.Fatal(e)
	}
	f := fact{Kind: "tool_call", Request: end.RequestID, Call: end.Call.ID, Message: &Message{Role: "assistant", Call: end.Call}}
	if err := a.store.receipt(&x, "succeeded", map[string]any{"finish": end.FinishReason, "usage": end.Usage, "provider": end.ProviderRequestID, "request": end.RequestID}, &f); err != nil {
		t.Fatal(err)
	}
	if _, e = a.store.prepare(ctx, end.RequestID, f.Call, map[string]any{"name": end.Call.Name, "version": a.tool.spec.Version, "call": end.Call}); e != nil {
		t.Fatal(e)
	}
	a.store.close()
	b := testAgent(t, m)
	defer b.store.close()
	if _, err := b.resume(ctx, nil); err != nil {
		t.Fatal(err)
	}
	if ownerSQL(t, "select count(*) from run.effects where kind='tool' and state='cancelled' and dispatch_generation=0") != "1" {
		t.Fatal("unsent tool dispatched")
	}
	if m.calls != 2 {
		t.Fatal("request replayed")
	}
	t.Log("pre-dispatch restart: one skipped pair, no tool execution")
}
