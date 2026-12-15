package live

import (
	"bytes"
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
	"github.com/Zhaottth/HiSuda/internal/server"
)

func fixture(t *testing.T, sql string) string {
	t.Helper()
	dir := os.Getenv("HISUDA_TEST_DIR")
	if dir == "" {
		t.Skip("requires tests/pg.sh")
	}
	cmd := exec.CommandContext(t.Context(), "psql", "-XqAt", "-U", "hisuda_migrator", "-v", "ON_ERROR_STOP=1")
	cmd.Env = []string{"PATH=" + os.Getenv("PATH"), "LD_LIBRARY_PATH=" + os.Getenv("LD_LIBRARY_PATH"), "PGHOST=127.0.0.1", "PGPORT=" + os.Getenv("PGPORT"), "PGDATABASE=hisuda_test", "PGPASSFILE=" + filepath.Join(dir, "migrator"), "PGOPTIONS=-c role=hisuda_owner"}
	cmd.Stdin = strings.NewReader(sql)
	out, e := cmd.Output()
	check(t, e)
	return strings.TrimSpace(string(out))
}

type unknown struct{ runtime.ModelInterface }

func (unknown) Complete(_ context.Context, r *runtime.ModelRequest) (runtime.ModelReply, error) {
	s, e := r.Claim()
	if e != nil {
		return runtime.ModelReply{}, e
	}
	return runtime.ModelReply{RequestID: s.RequestID}, errors.New("lost_response")
}

func TestT0802(t *testing.T) {
	if fixture(t, "select count(*) from app.reservations") != "0" {
		t.Fatal("requires empty fixture")
	}
	cfg, err := runtime.ReadDevConfig("../../deploy/dev.toml")
	check(t, err)
	live := os.Getenv("HISUDA_LIVE") == "T08.02"
	var model runtime.ModelInterface = unknown{}
	if live {
		model = providers.OpenAI{}
	}
	var out, diag bytes.Buffer
	start := time.Now()
	code := runtime.ChatSession(t.Context(), strings.NewReader("What is 17 plus 25? Reply with only the number.\n"), &out, &diag, model, false, false, cfg.Database, "once", false)
	t.Log(time.Since(start), diag.String())
	req := fixture(t, "select replace(request_id::text,'-','') from app.usage")
	if len(req) != 32 {
		t.Fatal("usage identity")
	}
	if live {
		if code != 0 || strings.TrimSpace(out.String()) != "42" || !strings.Contains(diag.String(), "usage=confirmed") {
			t.Fatal("real reply")
		}
		if fixture(t, `select h.state='settled' and consumed_amount=(measurement->>'Input')::int*8+(measurement->>'Output')::int*40
   and consumed_amount<reserved_amount and reserved_units=0 and used_units=(measurement->>'Input')::int+(measurement->>'Output')::int
   from app.reservations h cross join app.usage_revisions cross join app.quota_periods`) != "t" {
			t.Fatal("wrong usage")
		}
		t.Log(fixture(t, "select effect_id,consumed_amount from app.reservations"))
	} else {
		if code == 0 || fixture(t, "select state='disputed' and reserved_units=reserved_tokens and consumed_amount=0 from app.reservations cross join app.quota_periods") != "t" {
			t.Fatal("unknown must hold")
		}
		state, e := server.Reconcile(t.Context(), cfg.Database, req)
		check(t, e)
		if state != "unknown" {
			t.Fatal(state)
		}
		// Supply a controlled late observation, never an instruction to dispatch.
		fixture(t, `update run.effects set dispatch_evidence=jsonb_set(dispatch_evidence,'{events}',(dispatch_evidence->'events')||
   jsonb_build_object('phase','late','generation',1,'proof',jsonb_build_object('provider','late-fixture','request',replace(request_id::text,'-',''),
   'usage','{"State":"confirmed","Input":32,"Output":1,"CachedInput":0}'::jsonb)))`)
	}
	for range 2 {
		state, e := server.Reconcile(t.Context(), cfg.Database, req)
		check(t, e)
		if live && state != "confirmed" || !live && state != "reconciled" {
			t.Fatal(state)
		}
	}
	if fixture(t, `select count(*)=1 and (select sum(amount_micro)=0 from app.ledger_entries)
  and (select bool_and(balance_micro=(select sum(amount_micro) from app.ledger_entries where account_id=a.id)) from app.ledger_accounts a)
  and (select reserved_units=0 from app.quota_periods)
  from app.ledger_transactions where kind='usage'`) != "t" {
		t.Fatal("duplicate charge")
	}
	if !live && fixture(t, "select count(*)=2 and (select consumed_amount=296 from app.reservations) from app.usage_revisions") != "t" {
		t.Fatal("late revision")
	}
}
