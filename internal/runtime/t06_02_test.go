package runtime

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

func ownerSQL(t *testing.T, sql string) string {
	t.Helper()
	dir := os.Getenv("HISUDA_TEST_DIR")
	if dir == "" {
		t.Skip("requires disposable tests/pg.sh database")
	}
	cmd := exec.CommandContext(t.Context(), "psql", "-XqAt", "-v", "ON_ERROR_STOP=1", "-U", "hisuda_migrator")
	cmd.Env = append(os.Environ(), "PGOPTIONS=-c role=hisuda_owner", "PGPASSFILE="+filepath.Join(dir, "migrator"))
	cmd.Stdin = strings.NewReader(sql)
	b, e := cmd.CombinedOutput()
	if e != nil {
		t.Fatalf("%v %s", e, b)
	}
	return strings.TrimSpace(string(b))
}

type dbProtocol struct {
	ModelInterface
	calls int
	tool  bool
}

func (m *dbProtocol) Complete(ctx context.Context, r *ModelRequest) (ModelReply, error) {
	spec, e := r.Claim()
	if e != nil {
		return ModelReply{}, e
	}
	m.calls++
	if m.tool && m.calls == 1 {
		return ModelReply{RequestID: spec.RequestID, ProviderRequestID: "fixture-" + spec.RequestID, Usage: Usage{State: "confirmed", Input: 40, Output: 8}, FinishReason: "tool_calls", Call: ToolCall{ID: "calc", Name: "multiply_integers", Arguments: `{"a":7,"b":6}`}}, nil
	}
	return ModelReply{RequestID: spec.RequestID, ProviderRequestID: "fixture-" + spec.RequestID, Usage: Usage{State: "confirmed", Input: 40, Output: 8}, FinishReason: "stop", Text: "ACK"}, nil
}
func testAgent(t *testing.T, m ModelInterface) *AgentState {
	t.Helper()
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	c, err := ReadDevConfig("../../deploy/dev.toml")
	if err != nil {
		t.Fatal(err)
	}
	a, err := openAgent(t.Context(), c.Database, m)
	if err != nil {
		t.Fatal(err)
	}
	return a
}
func TestT0602(t *testing.T) {
	t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
	if ownerSQL(t, `select count(*) from app.bots b join run.sessions s on s.id=b.main_session_id join app.room_members m on m.room_id=b.default_dm_id where s.kind='main' and b.state='active'`) != "2" {
		t.Fatal("missing Main or DM members")
	}
	const restricted = `insert into run.sessions(tenant_id,bot_tenant_id,bot_id,kind,room_id,config_version,scope_ref)
 select b.tenant_id,b.tenant_id,b.id,'restricted',b.default_dm_id,1,jsonb_build_object('schema_version',1,'room',b.default_dm_id)
 from app.bots b on conflict do nothing;`
	var wg sync.WaitGroup
	for range 2 {
		wg.Go(func() { ownerSQL(t, restricted) })
	}
	wg.Wait()
	if ownerSQL(t, "select count(*) from run.sessions where kind='restricted'") != "1" {
		t.Fatal("duplicate room")
	}
	ownerSQL(t, `DO $$
 DECLARE s run.sessions; other uuid; r uuid;
 BEGIN
 SELECT * INTO STRICT s FROM run.sessions WHERE kind='main';
 BEGIN
 UPDATE run.sessions SET kind='child' WHERE id=s.id;
 RAISE EXCEPTION 'main mutable'; EXCEPTION WHEN check_violation THEN NULL;END;
 BEGIN
 INSERT INTO run.sessions(tenant_id,bot_tenant_id,bot_id,kind,config_version,scope_ref) VALUES(s.tenant_id,s.tenant_id,s.bot_id,'restricted',1,s.scope_ref);
 RAISE EXCEPTION 'empty room'; EXCEPTION WHEN check_violation THEN NULL;END;
 BEGIN
 INSERT INTO run.sessions(tenant_id,bot_tenant_id,bot_id,kind,room_id,config_version,scope_ref)
 SELECT uuidv7(),s.tenant_id,s.bot_id,'restricted',room_id,1,s.scope_ref FROM run.sessions WHERE kind='restricted';
 RAISE EXCEPTION 'room tenant'; EXCEPTION WHEN foreign_key_violation THEN NULL;END;
 BEGIN
 INSERT INTO run.sessions(tenant_id,bot_tenant_id,bot_id,config_version,scope_ref) VALUES(s.tenant_id,s.tenant_id,s.bot_id,1,s.scope_ref);
 RAISE EXCEPTION 'duplicate main'; EXCEPTION WHEN unique_violation THEN NULL;END;
 INSERT INTO app.bots(tenant_id,owner_user_id,name,persona,avatar)
 SELECT tenant_id,owner_user_id,'other','','' FROM app.bots WHERE id=s.bot_id RETURNING id INTO other;
 INSERT INTO app.rooms(tenant_id,owner_user_id,kind,title,state,dm_bot_id,creation_key)
 SELECT tenant_id,owner_user_id,'dm','other','active',id,'other' FROM app.bots WHERE id=other RETURNING id INTO r;
 INSERT INTO run.sessions(tenant_id,bot_tenant_id,bot_id,kind,room_id,config_version,scope_ref)
 VALUES(s.tenant_id,s.tenant_id,s.bot_id,'restricted',r,1,jsonb_build_object('schema_version',1,'room',r));
 IF (SELECT count(*) FROM run.sessions WHERE kind='restricted')<>2 THEN RAISE EXCEPTION 'room identity'; END IF;
 END $$;`)
	ctx := t.Context()
	m := &dbProtocol{tool: true}
	a := testAgent(t, m)
	cfg, e := ReadDevConfig("../../deploy/dev.toml")
	if e != nil {
		t.Fatal(e)
	}
	if b, e := openAgent(ctx, cfg.Database, m); e != nil {
		t.Fatal(e)
	} else {
		b.store.close()
	}
	a.inputKey = "fixed"
	ends, e := a.RunAgent(ctx, "calculate", TurnContext{}, nil)
	if e != nil || len(ends) != 2 {
		t.Fatal("tool", e)
	}
	a.history = nil
	a.store.close()
	b := testAgent(t, m)
	defer b.store.close()
	h := b.History()
	if len(h) != 4 || !strings.Contains(h[2].Message.Content, `"product":42`) || h[1].RequestID != h[2].RequestID || b.sessionID != a.sessionID {
		t.Fatal("history mismatch")
	}
	b.inputKey = "fixed"
	if _, err := b.RunAgent(ctx, "calculate", TurnContext{}, nil); err != errInputReplay || m.calls != 2 {
		t.Fatal("duplicate dispatched", err)
	}
	f := fact{Kind: "user_input", Input: "fixed", Mode: "direct", Message: &Message{Role: "user", Content: "calculate"}}
	b.store.revision--
	if replay, e := b.store.append(ctx, f); e != nil || !replay {
		t.Fatal("missing replay", e)
	}
	f.Message.Content = "changed"
	if _, e := b.store.append(ctx, f); e == nil || !strings.Contains(e.Error(), "HS001") {
		t.Fatal("expected conflict", e)
	}
	if n := ownerSQL(t, `select count(*) from run.history_entries`); n != "6" {
		t.Fatal(fmt.Sprint("unexpected count ", n))
	}
}
