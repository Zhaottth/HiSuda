package runtime

import (
	"context"
	"github.com/jackc/pgx/v5/pgxpool"
	"os"
	"testing"
)

func testPool(t *testing.T, role string) *pgxpool.Pool {
	t.Helper()
	c, e := ReadDevConfig("../../deploy/dev.toml")
	if e != nil {
		t.Fatal(e)
	}
	cfg, e := c.Database.Connection(role)
	if e != nil {
		t.Fatal(e)
	}
	cfg.MaxConns = 1
	p, e := pgxpool.NewWithConfig(t.Context(), cfg)
	if e != nil {
		t.Fatal(e)
	}
	t.Cleanup(p.Close)
	return p
}
func TestT0601(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	for _, role := range []string{"hisuda_api", "hisuda_runtime"} {
		p := testPool(t, role)
		ctx := t.Context()
		tx, e := p.Begin(ctx)
		if e != nil {
			t.Fatal(e)
		}
		if _, e = tx.Exec(ctx, "set local hisuda.tenant_id='stale'"); e != nil {
			t.Fatal(e)
		}
		if e = tx.Commit(ctx); e != nil {
			t.Fatal(e)
		}
		var ok bool
		if e = p.QueryRow(ctx, `select coalesce(current_setting('hisuda.tenant_id',true),'')='' and current_user=$1`, role).Scan(&ok); e != nil || !ok {
			t.Fatal("scope leaked", e)
		}
		ctx, cancel := context.WithCancel(ctx)
		cancel()
		if e = p.Ping(ctx); e == nil {
			t.Fatal("cancel ignored")
		}
	}
}
func TestDatabaseLimits(t *testing.T) {
	c, e := ReadDevConfig("../../deploy/dev.toml")
	if e != nil {
		t.Fatal(e)
	}
	c.Database.Total = 2
	if c.Database.valid() {
		t.Fatal("over budget")
	}
}
