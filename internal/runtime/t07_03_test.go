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
	"time"
)

const siblingSQL = `DO $$ DECLARE t uuid;u uuid;b uuid;s uuid;r uuid;
BEGIN
 SELECT id,owner_user_id INTO STRICT t,u FROM app.tenants WHERE settings @> '{"development":true}';
 INSERT INTO app.bots(tenant_id,owner_user_id,name,persona,avatar) VALUES(t,u,'second','second','second') RETURNING id INTO b;
 INSERT INTO run.sessions(tenant_id,bot_tenant_id,bot_id,config_version,scope_ref)
 VALUES(t,t,b,1,jsonb_build_object('schema_version',1,'owner',u,'purpose','dev_chat')) RETURNING id INTO s;
 INSERT INTO app.rooms(tenant_id,owner_user_id,kind,title,state,dm_bot_id,creation_key)
 VALUES(t,u,'dm','second','active',b,'dm/'||b) RETURNING id INTO r;
 INSERT INTO app.room_members(tenant_id,room_id,principal_tenant_id,user_id,bot_id,role,state)
 VALUES(t,r,t,u,NULL,'owner','active'),(t,r,t,NULL,b,'bot','active');
 UPDATE app.bots SET main_session_id=s,default_dm_id=r,state='active',revision=revision+1,updated_at=clock_timestamp() WHERE id=b;
END $$;
 INSERT INTO run.dispatch_scopes(tenant_id,consumer,admission_limit) SELECT id,'runtime',5 FROM app.tenants WHERE settings @> '{"development":true}' ON CONFLICT(tenant_id,consumer) DO UPDATE SET admission_limit=5;`

func parallelLive(t *testing.T) {
	ownerSQL(t, siblingSQL)
	cfg, err := os.ReadFile("../../deploy/dev.toml")
	if err != nil {
		t.Fatal(err)
	}
	other := filepath.Join(t.TempDir(), "second.toml")
	if err = os.WriteFile(other, []byte(strings.Replace(string(cfg), "[database]", "[database]\ndev_bot=\"second\"", 1)), 0600); err != nil {
		t.Fatal(err)
	}
	var wg sync.WaitGroup
	for i, path := range []string{"../../deploy/dev.toml", other} {
		wg.Go(func() {
			cmd := exec.CommandContext(t.Context(), filepath.Join(os.Getenv("HISUDA_TEST_DIR"), "hisuda"), "chat", "--config", path, "--input-id="+fmt.Sprint("p", i), "--stream")
			cmd.Stdin = strings.NewReader("Print the numbers 1 to 12, separated by spaces.\n")
			start := time.Now()
			out, e := cmd.CombinedOutput()
			t.Logf("elapsed=%s %s", time.Since(start), out)
			if e != nil || !strings.Contains(string(out), "provider_request_id=req_") {
				t.Errorf("dispatch %v", e)
			}
		})
	}
	wg.Wait()
	if ownerSQL(t, "select count(*)=2 and count(distinct session_id)=2 and max(created_at)<min(updated_at) from run.effects where state='succeeded'") != "t" {
		t.Fatal("no overlap")
	}
}
func TestT0703(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	if os.Getenv("HISUDA_LIVE") == "T07.03" {
		parallelLive(t)
		return
	}
	a := testAgent(t, &dbProtocol{})
	defer a.store.close()
	p := a.store.policy
	a.store.policy.Models = 0
	if _, e := a.RunAgent(t.Context(), "capacity", TurnContext{}, nil); e != errModelQueue {
		t.Fatal(e)
	}
	if ownerSQL(t, "select count(*) from run.runs where state='yielded'") != "1" || ownerSQL(t, "select count(*) from run.sessions where writer_owner is not null") != "0" {
		t.Fatal("wait held writer")
	}
	a.store.policy = p
	if _, e := a.resume(t.Context(), nil); e != nil {
		t.Fatal(e)
	}
	if ownerSQL(t, "select count(*) from run.effects where state='succeeded'") != "1" {
		t.Fatal("wakeup duplicated")
	}

	testIndependentRuns(t)
	ownerSQL(t, `DO $$ DECLARE t uuid;u uuid;b uuid; BEGIN
 SELECT owner_user_id INTO STRICT u FROM app.tenants;
 FOR j IN 1..2 LOOP
 INSERT INTO app.tenants(kind,owner_user_id,name,state) VALUES('personal',u,'load'||j,'active') RETURNING id INTO t;
 INSERT INTO app.tenant_members(tenant_id,user_id,role,state) VALUES(t,u,'owner','active');
 INSERT INTO run.dispatch_scopes(tenant_id,consumer,weight,admission_limit) VALUES(t,'runtime',j,5);
 FOR i IN 1..(CASE j WHEN 1 THEN 100 ELSE 40 END) LOOP
 INSERT INTO app.bots(tenant_id,owner_user_id,name,persona,avatar) VALUES(t,u,'b'||i,'','') RETURNING id INTO b;
 INSERT INTO run.events(tenant_id,consumer,source,kind,dedupe_key,payload_hash,payload,bot_tenant_id,bot_id,priority,foreground)
 VALUES(t,'runtime','load','input',i::text,encode(sha256(convert_to('{"schema_version": 1}','UTF8')),'hex'),'{"schema_version":1}',t,b,2,i%2=0);
 END LOOP;END LOOP;END $$;`)
	pick := func(want bool) string {
		t.Helper()
		var event *string
		var n int
		var reason string
		if e := a.store.pool.QueryRow(t.Context(), "select * from run.pick(null,$1,$2)", newID(), p).Scan(&event, &n, &reason); e != nil {
			t.Fatal(e)
		}
		if (n > 0) != want {
			t.Fatal("unexpected admission", n, reason)
		}
		if event == nil {
			return reason
		}
		return *event
	}
	p.Capacity = 0
	pick(false)
	p.Capacity = 1
	begin := time.Now()
	for range 24 {
		id := pick(true)
		pick(false)
		ownerSQL(t, "update run.events set state='dead',claim_until=null,claim_owner=null where id='"+id+"'")
	}
	share := ownerSQL(t, "select count(*) from run.events e join app.tenants t on t.id=e.tenant_id where e.state='dead' and t.name='load1'")
	t.Log("weighted 1:2 share out of 24", share, "elapsed", time.Since(begin))
	if share != "8" {
		t.Fatal("fairness")
	}
	ownerSQL(t, `update run.events set state='parked' where tenant_id=(select id from app.tenants where name='load2') and state='ready';
 update run.events set foreground=false,priority=5,bounded_step_ms=300000 where state='ready';
 update run.dispatch_scopes set last_human_at=clock_timestamp();`)
	pick(false)
	ownerSQL(t, "update run.dispatch_scopes set last_human_at=now()-interval '181 seconds'")
	pick(false)
	ownerSQL(t, "update run.events set bounded_step_ms=100 where state='ready'")
	pick(true)
	if ownerSQL(t, "select count(*) from run.events where borrowed_until is not null") != "1" {
		t.Fatal("borrow")
	}
	ownerSQL(t, `update run.events set state='dead',claim_owner=null,claim_until=null where state='claimed';
 update run.events set priority=3,foreground=true where state='ready';
 update run.events set priority=6,created_at=now()-interval '100 seconds' where state='ready' and dedupe_key='90';
 update run.events set deadline=now()-interval '1 second' where state='ready' and dedupe_key='91';`)
	p.Capacity = 2
	if ownerSQL(t, "select dedupe_key from run.events where id='"+pick(true)+"'") != "90" {
		t.Fatal("aging")
	}
	pick(true)
	pick(false)
	ownerSQL(t, `update run.events set state='dead',claim_owner=null,claim_until=null where state='claimed';
 update run.events set foreground=false where state='ready' and dedupe_key not in ('95','96');
 update run.events set priority=0 where state='ready' and not foreground;`)
	p.Capacity = 5
	for range 5 {
		pick(true)
	}
	pick(false)
	if ownerSQL(t, "select count(*) from run.events where state='claimed' and foreground") != "2" {
		t.Fatal("dynamic reserve")
	}
	if ownerSQL(t, "select state from run.events where dedupe_key='91' and deadline is not null") != "dead" {
		t.Fatal("deadline")
	}
	ownerSQL(t, "update run.events set state='dead',claim_owner=null,claim_until=null where state='claimed' and foreground;notify hisuda_ready")
	pick(true)
	t.Log("0/1/2/5, bounded borrow, long job rejected, aging, deadline and released slot")
}

type delayedModel struct {
	dbProtocol
	started, release chan struct{}
}

func (d *delayedModel) Complete(ctx context.Context, r *ModelRequest) (ModelReply, error) {
	close(d.started)
	select {
	case <-ctx.Done():
		return ModelReply{}, ctx.Err()
	case <-d.release:
		return d.dbProtocol.Complete(ctx, r)
	}
}
func testIndependentRuns(t *testing.T) {
	ownerSQL(t, siblingSQL)
	delay := &delayedModel{started: make(chan struct{}), release: make(chan struct{})}
	slow := testAgent(t, delay)
	defer slow.store.close()
	done := make(chan error, 1)
	go func() { _, err := slow.RunAgent(t.Context(), "slow", TurnContext{}, nil); done <- err }()
	select {
	case <-delay.started:
	case err := <-done:
		t.Fatal(err)
	case <-time.After(3 * time.Second):
		t.Fatal("blocked claim")
	}
	cfg, err := ReadDevConfig("../../deploy/dev.toml")
	if err != nil {
		t.Fatal(err)
	}
	cfg.Database.DevBot = "second"
	fast, err := openAgent(t.Context(), cfg.Database, &dbProtocol{})
	if err != nil {
		t.Fatal(err)
	}
	defer fast.store.close()
	_, err = fast.RunAgent(t.Context(), "fast", TurnContext{}, nil)
	close(delay.release)
	if err != nil {
		t.Fatal(err)
	}
	if err = <-done; err != nil {
		t.Fatal(err)
	}
}
