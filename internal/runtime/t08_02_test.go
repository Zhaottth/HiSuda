package runtime

import (
	"context"
	"os"
	"strings"
	"sync"
	"testing"
)

type metered struct {
	ModelInterface
	started chan struct{}
	release chan struct{}
}

func (m metered) Complete(ctx context.Context, r *ModelRequest) (ModelReply, error) {
	s, e := r.Claim()
	if e != nil {
		return ModelReply{}, e
	}
	m.started <- struct{}{}
	select {
	case <-m.release:
	case <-ctx.Done():
		return ModelReply{}, ctx.Err()
	}
	return ModelReply{RequestID: s.RequestID, ProviderRequestID: "meter/" + s.RequestID, Text: "ok", FinishReason: "stop", Usage: Usage{State: "confirmed", Input: 100, Output: 2, CachedInput: 10, CacheKnown: true}}, nil
}

func TestBudgetRace(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	ownerSQL(t, siblingSQL+"update app.quota_periods set limit_units=1900")
	m := metered{started: make(chan struct{}, 2), release: make(chan struct{})}
	a := testAgent(t, m)
	defer a.store.close()
	cfg, e := ReadDevConfig("../../deploy/dev.toml")
	if e != nil {
		t.Fatal(e)
	}
	cfg.Database.DevBot = "second"
	b, e := openAgent(t.Context(), cfg.Database, m)
	if e != nil {
		t.Fatal(e)
	}
	defer b.store.close()
	var wg sync.WaitGroup
	outcomes := make(chan error, 2)
	for _, agent := range []*AgentState{a, b} {
		wg.Go(func() { _, err := agent.RunAgent(t.Context(), "race", TurnContext{}, nil); outcomes <- err })
	}
	defer func() { close(m.release); wg.Wait() }()
	select {
	case <-m.started:
	case e := <-outcomes:
		t.Fatalf("no dispatch: %v", e)
	}
	select {
	case <-m.started:
		t.Fatal("overspend")
	case err := <-outcomes:
		if err == nil || !strings.Contains(err.Error(), "HS005") {
			t.Fatalf("expected quota: %v", err)
		}
	}
	if ownerSQL(t, "select count(*)=1 and max(reserved_tokens)=(select reserved_units from app.quota_periods) from app.reservations where state='open'") != "t" {
		t.Fatal("bad hold")
	}
	m.release <- struct{}{}
	if err := <-outcomes; err != nil {
		t.Fatal(err)
	}
	if ownerSQL(t, "select used_units=102 and reserved_units=0 and (select sum(steps_used) from run.root_scopes)=1 and (select sum(consumed_amount) from app.reservations)=880 from app.quota_periods") != "t" {
		t.Fatal("settlement")
	}
	t.Log("two bots, last weekly allocation held once, 102 tokens, 880 micro units")
}

func TestRootLimits(t *testing.T) {
	m := new(dbProtocol)
	a := testAgent(t, m)
	defer a.store.close()
	if _, _, err := a.steering.enqueue("limit", "test", "direct"); err != nil {
		t.Fatal(err)
	}
	a.drainSteering()
	for _, limits := range []string{"cost_limit_micro=1", "cost_limit_micro=10000000,token_limit=1", "token_limit=4096,steps_used=max_steps"} {
		ownerSQL(t, "update run.root_scopes set "+limits)
		req, e := NewDevRequest("test")
		if e != nil {
			t.Fatal(e)
		}
		req.spec.RootID = a.store.root
		req.spec.InputIDs = []string{"limit"}
		if _, err := a.store.startModel(t.Context(), req); err == nil || !strings.Contains(err.Error(), "HS005") {
			t.Fatalf("%s: %v", limits, err)
		}
		if ownerSQL(t, "select count(*) from app.reservations") != "0" {
			t.Fatal("partial reservation")
		}
	}
}
