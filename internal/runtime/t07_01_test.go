package runtime

import (
	"encoding/json"
	"os"
	"os/exec"
	"strings"
	"testing"
)

func expireOwner(t *testing.T) {
	ownerSQL(t, "update run.runs set claim_until=now() where state='active';update run.sessions set writer_until=now() where writer_owner is not null; update run.bot_leases set expires_at=now() where owner_run_id is not null;")
}
func TestT0701(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
	ctx := t.Context()
	a := testAgent(t, &dbProtocol{})
	defer a.store.close()
	if os.Getenv("HISUDA_COMPETE") == "1" {
		if _, _, err := a.steering.enqueue("other", "second", "direct"); err == nil || !strings.Contains(err.Error(), "queued") {
			t.Fatal(err)
		}
		return
	}
	if _, _, err := a.steering.enqueue("first", "first", "direct"); err != nil {
		t.Fatal(err)
	}
	if err := a.store.step("renew"); err != nil {
		t.Fatal(err)
	}
	cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestT0701$")
	cmd.Env = append(os.Environ(), "HISUDA_COMPETE=1")
	if b, e := cmd.CombinedOutput(); e != nil {
		t.Fatalf("%s %v", b, e)
	}
	if ownerSQL(t, "select count(*) from run.runs where state='active'") != "1" {
		t.Fatal("two active")
	}
	expireOwner(t)
	b := testAgent(t, &dbProtocol{})
	defer b.store.close()
	if e := b.recoverInput(ctx); e != nil {
		t.Fatal(e)
	}
	if a.store.run == b.store.run || a.store.root != b.store.root {
		t.Fatal("resume identity")
	}
	if e := a.store.step("renew"); e == nil {
		t.Fatal("stale writer")
	}
	if e := b.store.end("yielded"); e != nil {
		t.Fatal(e)
	}
	c := testAgent(t, &dbProtocol{})
	defer c.store.close()
	if _, e := c.resume(ctx, nil); e != nil {
		t.Fatal(e)
	}
	if _, err := c.store.claim(ctx, ownerSQL(t, "select id from run.events where state='ready'")); err != nil {
		t.Fatal(err)
	}
	ownerSQL(t, "update run.events set claim_until=now() where state='claimed'")
	if _, e := c.resume(ctx, nil); e != nil {
		t.Fatal(e)
	}
	if ownerSQL(t, "select count(*) from run.events where state='done'") != "2" {
		t.Fatal("lost event")
	}
	if _, e := c.store.pool.Exec(ctx, "select run.open_main(),run.append_history(1,1,'x','{}')"); e == nil {
		t.Fatal("legacy writer")
	}
	data, _ := json.Marshal(fact{Kind: "user_input", Input: "other", Mode: "direct", Message: &Message{Role: "user", Content: "changed"}})
	if _, e := c.store.pool.Exec(ctx, "select run.submit_input($1,null,$2,0,$3)", data, newID(), c.store.policy); e == nil {
		t.Fatal("conflict")
	}
	t.Log("two processes, old generation, same-root recovery, expired event, conflict")
}
