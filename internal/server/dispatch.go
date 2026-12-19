package server

import (
	"context"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"os"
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
			if name != "dm" && name != "child" && name != "prediction" && !(c.boxes != nil && (name == "dispatch" || name == "recovery")) {
				batch, stop = context.WithTimeout(ctx, 2*time.Second)
			}
			err := step(batch)
			if stop != nil {
				stop()
			}
			if err != nil && ctx.Err() == nil {
				if name == "dm" || name == "child" || name == "prediction" {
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
	// 旧库只运行其原有消费者。定时检查不依赖在线客户端。
	var rules bool
	if err := c.db.QueryRow(ctx, "select to_regprocedure('app.due_rules()') is not null").Scan(&rules); err == nil && rules {
		wg.Add(1)
		go loop("automation", nil, 250*time.Millisecond, c.tickRules)
	}
	if c.remote != nil {
		wg.Add(1)
		go loop("remote_receipts", nil, 200*time.Millisecond, c.remoteDue)
	}
	if c.dm != nil {
		// 跨 Bot 复用现有领取入口。同 Bot 仍由 PG 租约串行，零容量由原准入拒绝。
		for range max(1, min(c.policy.Models, c.policy.Capacity, 2)) {
			wg.Add(1)
			go loop("dm", c.messagesReady, 250*time.Millisecond, c.dm.Process)
		}
		// 只增加空闲消费者。共用 run.pick、执行容量和模型槽，给聊天留一席。
		for range max(0, min(c.policy.Models-1, c.policy.Capacity-1)) {
			wg.Add(1)
			go loop("child", nil, 250*time.Millisecond, func(ctx context.Context) error { return c.dm.ProcessChildWithReader(ctx, c.readSource) })
		}
		wg.Add(1)
		go loop("prediction", c.predictionsReady, 250*time.Millisecond, c.dm.Predict)
		wg.Add(1)
		go loop("inspection", nil, time.Second, c.dm.InspectChild)
		wg.Add(1)
		go loop("peer", nil, 250*time.Millisecond, c.dm.ProcessPeer)
		wg.Add(1)
		go loop("expiry", nil, time.Second, func(ctx context.Context) error {
			if _, err := c.db.Exec(ctx, "select app.reap_frames(),app.reap_predictions()"); err != nil {
				return err
			}
			_, err := c.db.Exec(ctx, "select app.reap_groups()")
			return err
		})
	}
	if c.worker != nil {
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
	if c.volume != nil {
		if e := c.volume.Close(); e != nil {
			log.Print("volume_close_failed")
		}
	}
	if c.dm != nil {
		c.dm.Close()
	}
	if c.worker != nil {
		c.worker.Close()
	}
	if c.dir != nil {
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
	var job *boxDispatch
	err = c.worker.QueryRow(ctx, "select app.start_box($1,$2::text::uuid,$3,$4)", *ev, worker, gen, c.boxes != nil && !c.boxes.draining).Scan(&job)
	if err != nil {
		return err
	}
	if job != nil {
		if job.Effect == "" || c.boxes == nil {
			return nil
		}
		return c.runBox(ctx, *job, worker)
	}
	if c.dir == nil {
		return errors.New("probe_unavailable")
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
		if c.dir == nil {
			break
		}
		if op.observed(c.dir) {
			if err = c.finish(ctx, op, nil, true); err != nil {
				return err
			}
		}
	}
	if c.boxes != nil {
		var job *boxDispatch
		if err := c.worker.QueryRow(ctx, "select app.box_due()").Scan(&job); err != nil {
			return err
		}
		if job != nil {
			return c.runBox(ctx, *job, nil)
		}
	}
	return nil
}

// 只消费服务端签发的一次性来源。回环出口仅供专库公开读测试。
func readChildPage(ctx context.Context, kind, target, effect string, until time.Time, current func(context.Context) bool) (json.RawMessage, error) {
	if kind != "page" {
		return nil, errScope
	}
	job, err := NewSourceRead("work", kind, target, effect, until, current)
	if err != nil {
		return nil, err
	}
	var proof SourceEvidence
	if os.Getenv("HISUDA_TEST_DIR") != "" && os.Getenv("HISUDA_TEST_PUBLIC_READ") == "1" && os.Getenv("HISUDA_TEST_LOCAL_CONNECT") == "1" {
		proof, err = job.ReadViaLoopback(ctx, 10808)
	} else {
		proof, err = job.Read(ctx)
	}
	if err != nil {
		return nil, err
	}
	return json.Marshal(proof)
}
