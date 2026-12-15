package runtime

import (
	"context"
	"errors"
	"github.com/jackc/pgx/v5/pgxpool"
	"time"
)

// Limits apply independently of the database connection pool.
type Dispatch struct {
	Capacity int  `toml:"execution_slots"`
	Models   int  `toml:"model_slots"`
	Active   int  `toml:"foreground_active_seconds"`
	Min      int  `toml:"reserve_min"`
	Max      int  `toml:"reserve_max"`
	Borrow   bool `toml:"allow_idle_borrow"`
	BorrowMS int  `toml:"borrow_step_ms"`
	Aging    int  `toml:"aging_seconds"`
	Queue    int  `toml:"queue_limit"`
	Wait     int  `toml:"queue_seconds"`
}

func (p Dispatch) valid() bool {
	return p.Capacity >= 0 && p.Capacity <= 256 && p.Models >= 0 && p.Models <= 256 && p.Active > 0 && p.Active <= 86400 && p.Min >= 1 && p.Max >= p.Min && p.Max <= 256 &&
		(p.Capacity < 2 || p.Min < p.Capacity) && (p.Models < 2 || p.Min < p.Models) && p.BorrowMS > 0 && p.BorrowMS <= 2000 && p.Aging > 0 && p.Queue > 0 && p.Queue <= 4096 && p.Wait > 0 && p.Wait <= 3600
}
func (s *historyStore) claim(ctx context.Context, ev string) (int64, error) {
	for retry := 0; ; retry++ {
		var n int64
		var reason string
		err := s.pool.QueryRow(ctx, "select generation,reason from run.pick($1,$2,$3)", ev, s.worker, s.policy).Scan(&n, &reason)
		if err != nil {
			return 0, dbFailure("claim", err)
		}
		if n == 0 {
			if retry < 3 && ctx.Err() == nil {
				waitReady(ctx, s.pool)
				continue
			}
			return 0, errors.New("queued: " + reason)
		}
		return n, nil
	}
}

// A listener is only an accelerator. Recheck committed predicates even on a
// missed notification or a bounded timeout.
func waitReady(ctx context.Context, p *pgxpool.Pool) {
	ctx, cancel := context.WithTimeout(ctx, 200*time.Millisecond)
	defer cancel()
	c, err := p.Acquire(ctx)
	if err != nil {
		return
	}
	defer c.Release()
	if _, err = c.Exec(ctx, "listen hisuda_ready"); err != nil {
		return
	}
	_, _ = c.Conn().WaitForNotification(ctx)
	clean, stop := context.WithTimeout(context.Background(), time.Second)
	defer stop()
	if _, err = c.Exec(clean, "unlisten hisuda_ready"); err != nil {
		_ = c.Conn().Close(clean)
	}
}

// One bounded scanner per active development session. SKIP LOCKED and a
// separate connection keep a slow observation off the claim path.
func (s *historyStore) scan(parent context.Context) func() {
	ctx, cancel := context.WithCancel(parent)
	done := make(chan struct{})
	go func() {
		defer close(done)
		ticker := time.NewTicker(time.Second)
		defer ticker.Stop()
		for {
			batch, stop := context.WithTimeout(ctx, 800*time.Millisecond)
			_, err := s.pool.Exec(batch, "select run.reconcile()")
			stop()
			if err != nil && ctx.Err() != nil {
				return
			}
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
			}
		}
	}()
	return func() { cancel(); <-done }
}
