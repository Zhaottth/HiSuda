package server

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/Zhaottth/HiSuda/internal/host"
	"github.com/coder/websocket"
)

type deskGrant struct {
	boxDispatch
	Epoch, Screen int64
	Mode          string
}

func (c *customers) deskGrant(ctx context.Context, tok []byte, id string, a host.Desktop) (deskGrant, error) {
	var g deskGrant
	pool := c.db
	if a.Action == "stop" || a.Action == "fenced" {
		pool = c.control
	}
	err := pool.QueryRow(ctx, "select app.desktop_access($1,$2,$3,$4,$5)", tok, id, a.Epoch, a.Action, a.Seq).Scan(&g)
	return g, err
}
func (e *boxEndpoint) desktop(ctx context.Context, g deskGrant, a host.Desktop) ([]byte, error) {
	a.Expires = g.Expires
	a.Epoch = g.Epoch
	a.Screen = g.Screen
	body := host.BoxBody{Desktop: &a, Provider: g.Provider, Action: host.BoxAction{Action: "desktop", Box: g.Resource, Generation: g.Generation}}
	p := host.Permit{Scope: host.Scope{Tenant: g.Tenant, Resource: g.Resource, Generation: g.Generation, Policy: g.Policy, Dispatch: g.Dispatch}, BodyHash: body.Hash(), Boot: e.boot, Effect: g.Effect, Operation: g.Operation, Issued: time.Now().Unix(), Expires: g.Expires}
	if !p.ValidTarget() || p.Expires <= p.Issued {
		return nil, errors.New("expired")
	}
	raw, _ := json.Marshal(host.BoxRequest{Request: host.Request{Permit: p, Signature: ed25519.Sign(e.identity.PrivateKey.(ed25519.PrivateKey), p.Message())}, Body: body})
	req, err := http.NewRequestWithContext(ctx, "POST", "https://"+e.address+host.BoxOperations, bytes.NewReader(raw))
	if err != nil {
		return nil, err
	}
	req.Host = host.NodeName
	req.Header.Set("Content-Type", "application/json")
	resp, err := e.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, errors.New("unconfirmed")
	}
	return io.ReadAll(io.LimitReader(resp.Body, 4<<20))
}

type deskCommand struct {
	Version int `json:"version"`
	host.Desktop
}
type deskFrame struct {
	Frame    string  `json:"frame"`
	PNG      []byte  `json:"png"`
	At       int64   `json:"at"`
	Ack      int64   `json:"ack"`
	Width    int     `json:"width"`
	Height   int     `json:"height"`
	Scale    int     `json:"scale"`
	Rotation int     `json:"rotation"`
	Surface  string  `json:"surface"`
	Events   []int64 `json:"events,omitempty"`
	Rejected bool    `json:"rejected,omitempty"`
	Released bool    `json:"released,omitempty"`
}

func (c *customers) desktop(w http.ResponseWriter, r *http.Request, tok []byte, id string) {
	if c.boxes == nil || r.Method != "POST" {
		reject(w, 404, "not_found")
		return
	}
	var in deskCommand
	if !decode(w, r, &in, "version", "action", "epoch", "seq?", "frame?", "kind?", "x?", "y?", "to_x?", "to_y?", "key?") {
		return
	}
	a := in.Desktop
	if in.Version != 1 || a.Epoch < 1 {
		reject(w, 422, "invalid_scope")
		return
	}
	switch a.Action {
	case "take", "login", "return", "stop":
		c.transfer(w, r, tok, id, a)
		return
	case "frame":
	case "input":
		if a.Seq < 1 || len(a.Frame) != 64 || a.X < 0 || a.Y < 0 || a.X >= 1920 || a.Y >= 1080 || a.ToX < 0 || a.ToY < 0 || a.ToX >= 1920 || a.ToY >= 1080 {
			reject(w, 422, "invalid_input")
			return
		}
		switch a.Kind {
		case "click", "double", "drag", "up", "down", "move":
		case "key":
			if a.Key < 32 || a.Key > 65535 {
				reject(w, 422, "invalid_key")
				return
			}
		default:
			reject(w, 422, "invalid_input")
			return
		}
	default:
		reject(w, 422, "invalid_action")
		return
	}
	if c.boxes.draining {
		reject(w, 503, "box_draining")
		return
	}
	ctx := r.Context()
	g, e := c.deskGrant(ctx, tok, id, a)
	if e != nil {
		failure(w, e)
		return
	}
	if g.Mode == "login" && a.Action == "input" {
		a.Action = "private"
	}
	raw, e := c.boxes.desktop(ctx, g, a)
	var f deskFrame
	if e != nil || json.Unmarshal(raw, &f) != nil {
		reject(w, 503, "desktop_unconfirmed")
		return
	}
	if f.Rejected {
		reject(w, 409, "stale_frame")
		return
	}
	if _, e = c.deskGrant(ctx, tok, id, host.Desktop{Action: "view", Epoch: g.Epoch}); e != nil {
		failure(w, e)
		return
	}
	reply(w, 200, f)
}

// WebSocket 仅中继禁用输入的 TigerVNC。输入另走带代次和确认水位的控制通道。
func (c *customers) desktopView(w http.ResponseWriter, r *http.Request) {
	parts := strings.Split(r.URL.Path, "/")
	cookies := r.CookiesNamed(sessionCookie)
	if len(parts) != 6 || c.boxes == nil || c.boxes.draining || !uuid.MatchString(parts[3]) || len(cookies) != 1 || r.Header.Get("Origin") != "https://localhost:8000" {
		reject(w, 403, "forbidden")
		return
	}
	ep, err := strconv.ParseInt(parts[4], 10, 64)
	a := host.Desktop{Action: "view", Epoch: ep, Kind: "start"}
	tok := digest(cookies[0].Value)
	if _, e := c.deskGrant(r.Context(), tok, parts[3], a); err != nil || e != nil {
		reject(w, 403, "expired")
		return
	}
	ws, e := websocket.Accept(w, r, nil)
	if e != nil {
		return
	}
	defer ws.CloseNow()
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	incoming := make(chan []byte, 2)
	ws.SetReadLimit(16384)
	go func() {
		defer cancel()
		for {
			typ, buf, e := ws.Read(ctx)
			if e != nil || typ != websocket.MessageBinary {
				return
			}
			select {
			case incoming <- buf:
			case <-ctx.Done():
				return
			}
		}
	}()
	var last deskGrant
	defer func() {
		if last.Epoch != 0 {
			end, stop := context.WithTimeout(context.Background(), time.Second)
			defer stop()
			last.Expires = time.Now().Unix() + 2
			_, _ = c.boxes.desktop(end, last, host.Desktop{Action: "view", Kind: "end"})
		}
	}()
	for ctx.Err() == nil {
		g, e := c.deskGrant(ctx, tok, parts[3], a)
		if e != nil {
			return
		}
		buf, e := c.boxes.desktop(ctx, g, a)
		if e != nil {
			return
		}
		last = g
		if len(buf) > 0 {
			if _, e = c.deskGrant(ctx, tok, parts[3], a); e != nil {
				return
			}
			if ws.Write(ctx, websocket.MessageBinary, buf) != nil {
				return
			}
		}
		a.Data = nil
		a.Kind = "poll"
		select {
		case a.Data = <-incoming:
		default:
		}
	}
}

func (c *customers) transfer(w http.ResponseWriter, r *http.Request, tok []byte, id string, a host.Desktop) {
	if c.boxes.draining && a.Action != "stop" {
		reject(w, 503, "box_draining")
		return
	}
	ctx := r.Context()
	var raw json.RawMessage
	step := func(finish bool) bool {
		e := c.control.QueryRow(ctx, "select app.desktop_transfer($1,$2,$3,$4,$5,$6)", tok, id, a.Epoch, a.Action, r.Header.Get("Idempotency-Key"), finish).Scan(&raw)
		if e != nil {
			failure(w, e)
			return false
		}
		return true
	}
	if !step(false) {
		return
	}
	var g struct {
		deskGrant
		Confirmed bool
	}
	if json.Unmarshal(raw, &g) != nil {
		reject(w, 503, "transfer_unconfirmed")
		return
	}
	if !g.Confirmed {
		a.Epoch = g.Epoch
		b, e := c.boxes.desktop(ctx, g.deskGrant, host.Desktop{Action: "fence"})
		var proof deskFrame
		if e != nil || json.Unmarshal(b, &proof) != nil || !proof.Released {
			reject(w, 503, "stop_unconfirmed")
			return
		}
		if !step(true) {
			return
		}
	}
	reply(w, 200, raw)
}
func (c *customers) desktopSource(ctx context.Context, kind, target, effect string, until time.Time, current func(context.Context) bool) (json.RawMessage, error) {
	parts := strings.Split(strings.TrimPrefix(target, "desktop://"), "/")
	denied := errors.New("desktop_source_unavailable")
	if kind != "screenshot" || len(parts) != 2 || !uuid.MatchString(parts[0]) || !current(ctx) || c.boxes.draining {
		return nil, denied
	}
	ep, e := strconv.ParseInt(parts[1], 10, 64)
	var g deskGrant
	if e != nil || ep < 1 || c.db.QueryRow(ctx, "select app.desktop_source($1,$2,$3)", effect, parts[0], ep).Scan(&g) != nil {
		return nil, denied
	}
	g.Effect = effect
	raw, e := c.boxes.desktop(ctx, g, host.Desktop{Action: "frame"})
	var f deskFrame
	if e != nil || json.Unmarshal(raw, &f) != nil || len(f.PNG) == 0 || fmt.Sprintf("%x", sha256.Sum256(f.PNG)) != f.Frame || !current(ctx) {
		return nil, denied
	}
	var verified deskGrant
	if c.db.QueryRow(ctx, "select app.desktop_source($1,$2,$3)", effect, parts[0], -ep).Scan(&verified) != nil || verified.Epoch != g.Epoch || verified.Screen != g.Screen || verified.Generation != g.Generation || !current(ctx) {
		return nil, denied
	}
	return json.Marshal(map[string]any{"effect": effect, "url": target, "accessed": time.Now().UTC(), "sha256": f.Frame, "result": "PNG 1920x1080", "license": "authorized desktop"})
}

// DesktopActionEvent is a sanitized, lightweight real-time action notification
// pushed to authorized desktop viewers. It NEVER carries typed text or secrets.
type DesktopActionEvent struct {
	Kind    string `json:"kind"`
	Phase   string `json:"phase,omitempty"`
	X       int    `json:"x,omitempty"`
	Y       int    `json:"y,omitempty"`
	ToX     int    `json:"to_x,omitempty"`
	ToY     int    `json:"to_y,omitempty"`
	Label   string `json:"label"`
	TS      int64  `json:"ts"`
	BotName string `json:"bot_name,omitempty"`
	Epoch   int64  `json:"epoch,omitempty"`
}

type desktopActionSub struct {
	device string
	epoch  int64
	ch     chan DesktopActionEvent
}

func sanitizeDesktopActionEvent(kind string, x, y, toX, toY int, phase string, epoch int64, botName string) DesktopActionEvent {
	ev := DesktopActionEvent{
		Kind:    kind,
		Phase:   phase,
		TS:      time.Now().UnixMilli(),
		BotName: botName,
		Epoch:   epoch,
	}
	switch kind {
	case "move":
		ev.X, ev.Y = x, y
		ev.Label = "正在移动指针"
	case "click":
		ev.X, ev.Y = x, y
		ev.Label = "正在点击"
	case "double":
		ev.X, ev.Y = x, y
		ev.Label = "正在双击"
	case "drag":
		ev.X, ev.Y, ev.ToX, ev.ToY = x, y, toX, toY
		ev.Label = "正在拖动"
	case "up", "down", "scroll":
		ev.Kind = "scroll"
		ev.X, ev.Y = x, y
		ev.Label = "正在滚动页面"
	case "type":
		// 安全红线：绝不透出任何键入原文或密码。
		ev.Label = "正在输入文字"
	case "key":
		// 安全红线：绝不透出按键内容或快捷键序列。
		ev.Label = "正在按键"
	default:
		ev.Label = "正在操作云电脑"
	}
	return ev
}

func (c *customers) publishDesktopAction(device string, ev DesktopActionEvent) {
	if c == nil || device == "" {
		return
	}
	c.desktopActions.Range(func(k, v any) bool {
		sub, ok := v.(*desktopActionSub)
		if !ok || sub.device != device {
			return true
		}
		if sub.epoch > 0 && ev.Epoch > 0 && sub.epoch != ev.Epoch {
			return true
		}
		select {
		case sub.ch <- ev:
		default:
			// Drop oldest if consumer is slow so execution never blocks.
			select {
			case <-sub.ch:
			default:
			}
			select {
			case sub.ch <- ev:
			default:
			}
		}
		return true
	})
}

func (c *customers) desktopActionsStream(w http.ResponseWriter, r *http.Request) {
	parts := strings.Split(r.URL.Path, "/")
	cookies := r.CookiesNamed(sessionCookie)
	if len(parts) != 6 || c.boxes == nil || c.boxes.draining || !uuid.MatchString(parts[3]) || len(cookies) != 1 || len(cookies[0].Value) != 64 {
		reject(w, 403, "forbidden")
		return
	}
	ep, err := strconv.ParseInt(parts[4], 10, 64)
	if err != nil || ep < 1 {
		reject(w, 403, "forbidden")
		return
	}
	tok := digest(cookies[0].Value)
	ctx := r.Context()
	if _, e := c.deskGrant(ctx, tok, parts[3], host.Desktop{Action: "view", Epoch: ep}); e != nil {
		reject(w, 403, "expired")
		return
	}
	ctrl := http.NewResponseController(w)
	deadline := time.Now().Add(30 * time.Minute)
	if ctrl.SetWriteDeadline(deadline) != nil {
		reject(w, 500, "stream_unavailable")
		return
	}
	w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Accel-Buffering", "no")
	flush := func(data string) bool {
		if ctrl.SetWriteDeadline(time.Now().Add(2*time.Second)) != nil {
			return false
		}
		if _, e := fmt.Fprint(w, data); e != nil {
			return false
		}
		if ctrl.Flush() != nil {
			return false
		}
		return ctrl.SetWriteDeadline(deadline) == nil
	}
	if !flush("retry: 1000\n\n") {
		return
	}
	sub := &desktopActionSub{device: parts[3], epoch: ep, ch: make(chan DesktopActionEvent, 16)}
	c.desktopActions.Store(sub, sub)
	defer c.desktopActions.Delete(sub)
	heartbeat := time.NewTicker(10 * time.Second)
	defer heartbeat.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case ev := <-sub.ch:
			raw, e := json.Marshal(ev)
			if e != nil {
				continue
			}
			if !flush(fmt.Sprintf("event: action\ndata: %s\n\n", raw)) {
				return
			}
		case <-heartbeat.C:
			if _, e := c.deskGrant(ctx, tok, parts[3], host.Desktop{Action: "view", Epoch: ep}); e != nil {
				return
			}
			if !flush(": heartbeat\n\n") {
				return
			}
		}
	}
}
