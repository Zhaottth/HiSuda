package runtime

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func liveChat(t *testing.T, key, prompt string) string {
	t.Helper()
	exe := filepath.Join(os.Getenv("HISUDA_TEST_DIR"), "hisuda")
	cmd := exec.CommandContext(t.Context(), exe, "chat", "--config", "../../deploy/dev.toml", "--input-id="+key)
	cmd.Stdin = strings.NewReader(prompt + "\n")
	start := time.Now()
	out, err := cmd.CombinedOutput()
	t.Logf("elapsed=%s %s", time.Since(start), out)
	if err != nil {
		t.Fatal(err)
	}
	return string(out)
}
func TestT0702(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	if os.Getenv("HISUDA_LIVE") == "T07.02" {
		const prompt = "What is 17 plus 25? Reply with only the number."
		out := liveChat(t, "once", prompt)
		if !strings.Contains(out, "42") || !strings.Contains(out, "provider_request_id=req_") {
			t.Fatal("live receipt")
		}
		// Reopening with no credentials must still return the original acknowledgement.
		t.Setenv(DevKey, "")
		if !strings.Contains(liveChat(t, "once", prompt), "input_replayed") {
			t.Fatal("duplicate")
		}
		if ownerSQL(t, "select count(*) from run.effects where state='succeeded' and receipt->>'provider' like 'req_%'") != "1" {
			t.Fatal("missing receipt")
		}
		t.Log(ownerSQL(t, "select operation_key from run.effects"))
		return
	}
	ctx := t.Context()
	t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
	m := &dbProtocol{tool: true}
	a := testAgent(t, m)
	if _, _, e := a.steering.enqueue("stable", "calculate", "direct"); e != nil {
		t.Fatal(e)
	}
	a.drainSteering()
	req, _ := NewDevRequest("calculate")
	req.spec.RootID = a.store.root
	req.spec.RunID = ""
	if err := a.project(req, TurnContext{}); err != nil {
		t.Fatal(err)
	}
	id := req.spec.RequestID
	x, err := a.store.prepare(ctx, id, "", map[string]any{"spec": req.spec})
	if err != nil {
		t.Fatal(err)
	}
	if _, err = a.store.prepare(ctx, id, "", map[string]any{"changed": true}); err == nil {
		t.Fatal("changed intent")
	}
	if m.calls != 0 {
		t.Fatal("sent before commit")
	}
	if err = a.store.transition(ctx, &x, "dispatching", nil, &fact{Kind: "invalid"}); err == nil {
		t.Fatal("partial dispatch")
	}
	if ownerSQL(t, "select state from run.effects") != "prepared" {
		t.Fatal("rollback")
	}
	a.store.close()
	b := testAgent(t, m)
	if _, e := b.resume(ctx, nil); e != nil {
		t.Fatal(e)
	}
	if m.calls != 2 || ownerSQL(t, "select count(*) from run.effects where state='succeeded' and dispatch_generation=1") != "3" {
		t.Fatal("tool or model duplicated")
	}
	if ownerSQL(t, "select count(*) from run.effects where operation_key='"+x.op+"' and receipt is not null") != "1" {
		t.Fatal("new key")
	}
	b.store.close()
	c := testAgent(t, m)
	if _, err = c.resume(ctx, nil); err == nil || m.calls != 2 {
		t.Fatal("duplicate receipt")
	}
	if _, _, err = c.steering.enqueue("expiry", "expire", "direct"); err != nil {
		t.Fatal(err)
	}
	fault, err := NewDevRequest("expire")
	if err != nil {
		t.Fatal(err)
	}
	fault.spec.RootID = c.store.root
	y, err := c.store.prepare(ctx, fault.spec.RequestID, "", map[string]any{"spec": fault.spec})
	if err != nil {
		t.Fatal(err)
	}
	if err = c.store.transition(ctx, &y, "dispatching", nil, nil); err != nil {
		t.Fatal(err)
	}
	ownerSQL(t, "update run.effects set dispatch_until=now() where state='dispatching'")
	if _, err = c.store.pool.Exec(ctx, "select run.reconcile()"); err != nil {
		t.Fatal(err)
	}
	if err = c.store.receipt(&y, "succeeded", map[string]any{}, nil); err == nil {
		t.Fatal("late overwrite")
	}
	if err = c.store.transition(ctx, &y, "dispatching", nil, nil); err == nil {
		t.Fatal("unknown resent")
	}
	if ownerSQL(t, "select count(*) from run.effects where state='unknown' and dispatch_generation=2") != "1" {
		t.Fatal("reclaim")
	}
	if err = c.store.end("interrupted"); err != nil {
		t.Fatal(err)
	}
	c.drainSteering()
	c.inputKey = "unknown"
	c.model = lostReply{m}
	if _, err = c.RunAgent(ctx, "uncertain", TurnContext{}, nil); err == nil {
		t.Fatal("missing unknown")
	}
	c.store.close()
	if ownerSQL(t, "select count(*) from run.effects where state='unknown' and dispatch_generation=1") != "1" {
		t.Fatal("not unknown")
	}
	rejectedHistory(t, "request_outcome_unknown")
	if m.calls != 3 {
		t.Fatal("resent")
	}
	t.Log("prepared across Runs, stable attempt, native tool, lost reply and terminal replay")
}

type lostReply struct{ *dbProtocol }

func (l lostReply) Complete(ctx context.Context, r *ModelRequest) (ModelReply, error) {
	end, _ := l.dbProtocol.Complete(ctx, r)
	return end, errors.New("lost")
}
