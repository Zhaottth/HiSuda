package server

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"sync/atomic"
	"time"

	"github.com/Zhaottth/HiSuda/internal/desktop"
	"github.com/Zhaottth/HiSuda/internal/host"
	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/jackc/pgx/v5/pgconn"
)

type computerWorker struct {
	c                   *customers
	run, worker, device string
	gen, epoch          int64
	frame, speed        string
	lease               atomic.Int64
	permit              atomic.Pointer[deskGrant]
	lastFrame           string
}
type computerGrant struct {
	deskGrant
	Device, Account, Speed string
	Pending                bool
	Seq                    int64
}

var errComputer = errors.New("desktop_control_lost")

func (w *computerWorker) access(ctx context.Context, op string, p map[string]any) (computerGrant, error) {
	var g computerGrant
	if w.c.boxes.draining && op != "close" {
		return g, errComputer
	}
	if p == nil {
		p = map[string]any{}
	}
	p["enabled"] = w.c.batchEnabled()
	p["fast"] = fastEnabled()
	p["device"] = w.device
	p["epoch"] = w.epoch
	e := w.c.db.QueryRow(ctx, "select app.computer_access($1,$2,$3,$4,$5)", w.run, w.worker, w.gen, op, p).Scan(&g)
	if e != nil {
		var pg *pgconn.PgError
		if errors.As(e, &pg) {
			return g, fmt.Errorf("computer %s: %s", op, pg.Code)
		}
		return g, e
	}
	if op != "open" && op != "close" && (g.Epoch != w.epoch || g.Device != w.device || (w.speed == "" && g.Mode != "watch" || w.speed != "" && (g.Mode != "sky" || g.Speed != w.speed))) {
		return g, errComputer
	}
	return g, nil
}
func (c *customers) openComputer(ctx context.Context, run, worker string, gen int64) (runtime.Computer, error) {
	w := &computerWorker{c: c, run: run, worker: worker, gen: gen}
	ctx, cancel := context.WithTimeout(ctx, 35*time.Second)
	defer cancel()
	for {
		g, e := w.access(ctx, "open", map[string]any{"capacity": c.policy.Queue})
		if e != nil {
			return nil, e
		}
		if !g.Pending {
			w.device, w.epoch, w.speed = g.Device, g.Epoch, g.Speed
			return w, nil
		}
		select {
		case c.wake <- struct{}{}:
		default:
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(350 * time.Millisecond):
		}
	}
}
func (w *computerWorker) Current(ctx context.Context) bool {
	g, e := w.access(ctx, "check", nil)
	if w.speed == "" {
		return e == nil
	}
	if e != nil {
		w.interrupt()
		return false
	}
	w.permit.Store(&g.deskGrant)
	if at := w.lease.Load(); at > 0 && time.Now().UnixMilli() > at && w.lease.CompareAndSwap(at, time.Now().Add(750*time.Millisecond).UnixMilli()) {
		call, cancel := context.WithTimeout(context.WithoutCancel(ctx), 2*time.Second)
		defer cancel()
		raw, err := w.c.boxes.desktop(call, g.deskGrant, host.Desktop{Action: "sky_lease"})
		var result struct{ OK bool }
		if err != nil || json.Unmarshal(raw, &result) != nil || !result.OK {
			w.interrupt()
			return false
		}
	}
	return true
}
func (w *computerWorker) Close() {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	w.lease.Store(0)
	if w.speed != "" {
		if g := w.permit.Load(); g != nil {
			_, _ = w.c.boxes.desktop(ctx, *g, host.Desktop{Action: "sky_end"})
		}
	}
	_, _ = w.access(ctx, "close", nil)
}

// 截图、许可和回执分事务。等待模型期间不持有设备锁，不把截图存入聊天记录。
func (w *computerWorker) Snapshot(ctx context.Context) (runtime.ComputerFrame, error) {
	var out runtime.ComputerFrame
	g, e := w.access(ctx, "frame", nil)
	if e != nil {
		return out, e
	}
	call, cancel := context.WithTimeout(context.WithoutCancel(ctx), 3*time.Second)
	a := host.Desktop{Action: "frame", Kind: "keyframe"}
	if g.Speed != "" {
		a.Action = "sky_frame"
		a.Frame = w.lastFrame
	}
	raw, e := w.c.boxes.desktop(call, g.deskGrant, a)
	cancel()
	var f struct {
		deskFrame
		Targets []desktop.Control
	}
	if e != nil || json.Unmarshal(raw, &f) != nil || f.Rejected || f.Width != 1920 || f.Height != 1080 || f.Surface != "X11:18" || len(f.PNG) == 0 || fmt.Sprintf("%x", sha256.Sum256(f.PNG)) != f.Frame {
		return out, errComputer
	}
	if _, e = w.access(ctx, "observed", nil); e != nil {
		return out, e
	}
	if g.Speed != "" {
		w.permit.Store(&g.deskGrant)
		w.lease.Store(time.Now().Add(750 * time.Millisecond).UnixMilli())
		w.lastFrame = f.Frame
	}
	w.frame = f.Frame
	return runtime.ComputerFrame{Speed: g.Speed, Targets: f.Targets, Device: g.Device, Account: g.Account, Frame: f.Frame, PNG: f.PNG, Epoch: g.Epoch, Seq: f.Ack}, nil
}
func (w *computerWorker) Execute(ctx context.Context, a runtime.ComputerAction) error {
	if a.Frame == "" || w.frame != a.Frame {
		return errComputer
	}
	w.frame = ""
	tool := a.Kind
	switch tool {
	case "double":
		tool = "double_click"
	case "up", "down":
		tool = "scroll"
	}
	p := map[string]any{"request": a.Request, "tool": "computer_" + tool, "kind": a.Kind, "frame": a.Frame}
	// 等待可被接管直接取消，不留下尚未执行的输入许可。
	if tool == "wait" {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(time.Duration(a.MS) * time.Millisecond):
		}
	}
	g, e := w.access(ctx, "input", p)
	if e != nil {
		return e
	}
	wait := 350 * time.Millisecond
	if a.Kind == "click" || a.Kind == "double" || a.Kind == "key" {
		wait = 1200 * time.Millisecond
	}
	p["ack"] = g.Seq
	p["outcome"] = "confirmed"
	if tool == "wait" || tool == "screenshot" {
		wait = 0
	} else {
		in := host.Desktop{Action: "input", Kind: a.Kind, Frame: a.Frame, Seq: g.Seq, X: a.X, Y: a.Y, ToX: a.ToX, ToY: a.ToY, Text: a.Text, UntilMS: time.Now().Add(580 * time.Millisecond).UnixMilli()}
		if a.Kind == "key" {
			var ok bool
			in.Keys, ok = runtime.ComputerKeys(a.Key)
			if !ok {
				return errComputer
			}
		}
		w.c.publishDesktopAction(w.device, sanitizeDesktopActionEvent(a.Kind, a.X, a.Y, a.ToX, a.ToY, "start", w.epoch, ""))
		// 已送 Host 后必须收完本次回执。抢占由独立 fence 中断，不截断共享 PTY。
		call, cancel := context.WithTimeout(context.WithoutCancel(ctx), 3*time.Second)
		raw, err := w.c.boxes.desktop(call, g.deskGrant, in)
		cancel()
		var result struct {
			Ack             int64
			Rejected, Stale bool
		}
		if err != nil || json.Unmarshal(raw, &result) != nil {
			return errComputer
		}
		if result.Rejected && result.Stale {
			p["outcome"] = "stale"
		} else if result.Rejected || result.Ack != g.Seq {
			return errComputer
		}
	}
	if _, e = w.access(ctx, "receipt", p); e != nil {
		return e
	}
	if p["outcome"] == "stale" {
		return runtime.ErrComputerStale
	}
	if tool != "wait" && tool != "screenshot" {
		w.c.publishDesktopAction(w.device, sanitizeDesktopActionEvent(a.Kind, a.X, a.Y, a.ToX, a.ToY, "done", w.epoch, ""))
	}
	return w.waitForSettle(ctx, g.deskGrant, wait)
}

func (w *computerWorker) waitForSettle(ctx context.Context, g deskGrant, maxWait time.Duration) error {
	if maxWait <= 0 {
		return nil
	}
	start := time.Now()
	maxMS := int(maxWait.Milliseconds())
	if maxMS > 1200 {
		maxMS = 1200
	}
	if w.c != nil && w.c.boxes != nil {
		callCtx, cancel := context.WithTimeout(ctx, maxWait+150*time.Millisecond)
		raw, err := w.c.boxes.desktop(callCtx, g, host.Desktop{Action: "settle", MaxMS: maxMS, QuietMS: 150})
		cancel()
		if err == nil {
			var res struct {
				Settled bool `json:"settled"`
			}
			if json.Unmarshal(raw, &res) == nil && res.Settled {
				return nil
			}
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
	}
	rem := maxWait - time.Since(start)
	if rem <= 0 {
		return nil
	}
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(rem):
		return nil
	}
}

func (c *customers) batchEnabled() bool {
	return c.skyReady && c.boxes != nil && !c.boxes.draining && os.Getenv("HISUDA_SKYDIVE") == "tencent:sky"
}
func fastEnabled() bool { return os.Getenv("HISUDA_SKYDIVE_FAST") == "isolated" }

// 不等当前段占用的 PTY，沿独立中断通道封锁旧代次。
func (w *computerWorker) interrupt() {
	if g := w.permit.Swap(nil); g != nil {
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		defer cancel()
		_, _ = w.c.boxes.desktop(ctx, *g, host.Desktop{Action: "stop_input"})
	}
}
func (w *computerWorker) ExecuteBatch(ctx context.Context, request, frame string, b desktop.Batch) (desktop.Report, error) {
	var r desktop.Report
	if frame == "" || w.frame != frame || w.speed == "" || w.speed != b.Speed {
		return r, errComputer
	}
	w.frame = ""
	g, e := w.access(ctx, "batch", map[string]any{"request": request, "frame": frame, "frame_id": b.FrameID})
	if e != nil {
		return r, e
	}
	_, limit := desktop.Pace(b.Speed)
	w.lease.Store(0)
	call, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	raw, e := w.c.boxes.desktop(call, g.deskGrant, host.Desktop{Action: "action_batch", Frame: frame, Seq: g.Seq, Batch: &b, UntilMS: time.Now().UnixMilli() + limit + 320})
	if e != nil || json.Unmarshal(raw, &r) != nil || !r.Valid(b, g.Seq) {
		w.interrupt()
		return r, fmt.Errorf("batch proof invalid: transport=%v bytes=%d expected=%d ack=%d items=%d released=%t", e, len(raw), g.Seq, r.Ack, len(r.Items), r.Released)
	}
	return r, nil
}
