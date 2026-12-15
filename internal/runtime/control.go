package runtime

import (
	"context"
	"os"
	"os/signal"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

// An independent low-privilege control connection never queues behind model work.
func StopWork(parent context.Context, d *Database, id string, root bool) (string, error) {
	ctx, cancel := context.WithTimeout(parent, 4*time.Second)
	defer cancel()
	cfg, err := d.Connection("hisuda_runtime")
	if err != nil {
		return "", err
	}
	cfg.MaxConns = 1
	p, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		return "", dbFailure("control", err)
	}
	defer p.Close()
	var result string
	if err = p.QueryRow(ctx, "select run.stop_work($1,$2)", id, root).Scan(&result); err != nil {
		return "", dbFailure("control", err)
	}
	return result, nil
}

func (s *historyStore) interrupt(parent context.Context, d *Database) (context.Context, func()) {
	if s == nil {
		return signal.NotifyContext(parent, os.Interrupt)
	}
	ctx, cancel := context.WithCancel(parent)
	ch := make(chan os.Signal, 1)
	signal.Notify(ch, os.Interrupt)
	done := make(chan struct{})
	go func() {
		defer close(done)
		select {
		case <-ch:
			s.control.Lock()
			id := s.active
			s.control.Unlock()
			if id != "" {
				_, _ = StopWork(context.Background(), d, id, false)
			}
			cancel()
		case <-ctx.Done():
		}
	}()
	return ctx, func() { signal.Stop(ch); cancel(); <-done }
}

// Notifications carry no authority. Verify all epochs on wake and on timeout.
func (s *historyStore) listen(ctx context.Context, scope *CancellationScope, rid string, gen int64) {
	c, err := s.pool.Acquire(ctx)
	if err != nil {
		if ctx.Err() == nil {
			scope.Cancel(TerminationRevoked)
		}
		return
	}
	defer c.Release()
	if _, err = c.Exec(ctx, "listen hisuda_stop"); err != nil {
		scope.Cancel(TerminationRevoked)
		return
	}
	defer func() {
		cleanup, cancel := context.WithTimeout(context.Background(), time.Second)
		defer cancel()
		if _, e := c.Exec(cleanup, "unlisten hisuda_stop"); e != nil {
			_ = c.Conn().Close(cleanup)
		}
	}()
	for ctx.Err() == nil {
		var active bool
		if err = c.QueryRow(ctx, "select run.running($1,$2,$3)", rid, s.worker, gen).Scan(&active); err != nil {
			if ctx.Err() == nil {
				scope.Cancel(TerminationRevoked)
			}
			return
		}
		if !active {
			scope.Cancel(TerminationUserCanceled)
			return
		}
		check, cancel := context.WithTimeout(ctx, 300*time.Millisecond)
		_, err = c.Conn().WaitForNotification(check)
		expired := check.Err() != nil
		cancel()
		if err != nil && !expired {
			scope.Cancel(TerminationRevoked)
			return
		}
	}
}

// Keep the original attempt identity after the Run has ended. No state
// transitions or second tool_result are allowed on this path.
func (s *historyStore) keepLate(rid string, x attempt, done <-chan ToolOutcome) {
	s.late.Go(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		select {
		case <-ctx.Done():
		case result := <-done:
			_, _ = s.pool.Exec(ctx, "select run.late_fact($1,$2,$3,$4,$5)", x.op, x.generation, rid, s.worker, map[string]any{"schema_version": 1, "tool": result})
		}
	})
}
