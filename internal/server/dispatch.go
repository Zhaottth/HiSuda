package server

import (
	"context"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/jackc/pgx/v5"
)

func (c *customers) command(w http.ResponseWriter, r *http.Request, token []byte, parts []string) {
	target := parts[2]
	act := "bot.rename"
	fields := []string{"version", "expected_revision"}
	if len(parts) == 4 {
		if c.dir == nil {
			reject(w, 503, "probe_disabled")
			return
		}
		act = "bot.probe"
	} else {
		fields = append(fields, "name")
	}
	var in struct {
		Version  int
		Expected int64 `json:"expected_revision"`
		Name     string
	}
	if !decode(w, r, &in, fields...) {
		return
	}
	if in.Version != 1 || in.Expected < 1 {
		reject(w, 422, "invalid_revision")
		return
	}
	var result json.RawMessage
	err := c.db.QueryRow(r.Context(), "select app.bot_command($1,$2,$3,$4,$5,$6,$7)", token, act, target, r.Header.Get("Idempotency-Key"), strings.TrimSpace(in.Name), in.Expected, c.policy.Queue).Scan(&result)
	if err != nil {
		failure(w, err)
		return
	}
	if act == "bot.probe" {
		select {
		case c.wake <- struct{}{}:
		default:
		}
		reply(w, 202, result)
		return
	}
	reply(w, 200, result)
}

func (c *customers) operation(w http.ResponseWriter, r *http.Request, token []byte, parts []string) {
	var key any
	pool := c.db
	if len(parts) == 4 {
		var in struct{ Version int }
		if !decode(w, r, &in, "version") {
			return
		}
		if in.Version != 1 {
			reject(w, 422, "invalid_version")
			return
		}
		key = r.Header.Get("Idempotency-Key")
		pool = c.control
	}
	var result json.RawMessage
	if err := pool.QueryRow(r.Context(), "select app.product_status($1,$2,$3)", token, parts[2], key).Scan(&result); err != nil {
		failure(w, err)
		return
	}
	reply(w, 200, result)
}

// A bounded worker reads only product events. The independent receipt scanner
// never sends an operation, even when the original writer has disappeared.
func (c *customers) start(parent context.Context) func() {
	ctx, cancel := context.WithCancel(parent)
	var wg sync.WaitGroup
	loop := func(name string, wake <-chan struct{}, interval time.Duration, step func(context.Context) error) {
		defer wg.Done()
		ticker := time.NewTicker(interval)
		defer ticker.Stop()
		for ctx.Err() == nil {
			batch := ctx
			var stop context.CancelFunc
			if name != "dm" && name != "prediction" {
				batch, stop = context.WithTimeout(ctx, 2*time.Second)
			}
			err := step(batch)
			if stop != nil {
				stop()
			}
			if err != nil && ctx.Err() == nil {
				if name == "dm" || name == "prediction" {
					log.Printf("%s_step: %v", name, err)
				} else {
					log.Printf("product_%s_unconfirmed", name)
				}
			}
			select {
			case <-ctx.Done():
				return
			case <-wake:
			case <-ticker.C:
			}
		}
	}
	if c.dm != nil {
		wg.Add(1)
		go loop("dm", c.messagesReady, 250*time.Millisecond, c.dm.Process)
		wg.Add(1)
		go loop("prediction", c.predictionsReady, 250*time.Millisecond, c.dm.Predict)
		wg.Add(1)
		go loop("expiry", nil, time.Second, func(ctx context.Context) error {
			_, err := c.db.Exec(ctx, "select app.reap_frames(),app.reap_predictions()")
			return err
		})
	}
	if c.dir != nil {
		wg.Add(2)
		go loop("recovery", nil, 500*time.Millisecond, c.recover)
		go loop("dispatch", c.wake, 250*time.Millisecond, c.dispatch)
	}
	return func() {
		cancel()
		wg.Wait()
	}
}
func (c *customers) close() {
	if c.dm != nil {
		c.dm.Close()
	}
	if c.dir != nil {
		c.worker.Close()
		if err := c.dir.Close(); err != nil {
			log.Print("probe_close_failed")
		}
	}
	c.control.Close()
	c.db.Close()
}
func (c *customers) dispatch(ctx context.Context) error {
	var ev *string
	var gen int64
	var reason string
	worker := nonce()
	err := c.worker.QueryRow(ctx, "select event_id::text,generation,reason from run.pick(null,$1::text::uuid,$2)", worker, c.policy).Scan(&ev, &gen, &reason)
	if err != nil || gen == 0 {
		return err
	}
	if ev == nil {
		return errors.New("missing_product_event")
	}
	var op operation
	err = c.worker.QueryRow(ctx, "select eid::text,attempt,proof from app.start_product($1,$2::text::uuid,$3)", *ev, worker, gen).Scan(&op.id, &op.generation, &op.proof)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	if ctx.Err() != nil {
		return ctx.Err()
	}
	ok := op.execute(c.dir)
	return c.finish(ctx, op, worker, ok)
}
func (c *customers) finish(ctx context.Context, op operation, worker any, ok bool) error {
	var state string
	err := c.worker.QueryRow(ctx, "select app.finish_product($1,$2::text::uuid,$3,$4,$5)", op.id, worker, op.generation, op.proof, ok).Scan(&state)
	if err != nil {
		log.Printf("product effect=%s generation=%d result_unconfirmed", op.id, op.generation)
	}
	if err == nil && state != "succeeded" {
		log.Printf("product effect=%s generation=%d state=%s", op.id, op.generation, state)
	}
	return err
}
func (c *customers) recover(ctx context.Context) error {
	rows, err := c.worker.Query(ctx, "select eid::text,attempt,proof from app.probe_due()")
	if err != nil {
		return err
	}
	batch, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (operation, error) {
		var op operation
		err := r.Scan(&op.id, &op.generation, &op.proof)
		return op, err
	})
	if err != nil {
		return err
	}
	for _, op := range batch {
		if op.observed(c.dir) {
			if err = c.finish(ctx, op, nil, true); err != nil {
				return err
			}
		}
	}
	return nil
}
