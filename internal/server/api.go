package server

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"os"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

type devOperation struct {
	digest [32]byte
	scope  *runtime.CancellationScope
	result event
}
type event struct {
	Version  int            `json:"version"`
	Kind     string         `json:"kind"`
	Text     string         `json:"text,omitempty"`
	Request  string         `json:"request_id,omitempty"`
	Provider string         `json:"provider_id,omitempty"`
	Usage    *runtime.Usage `json:"usage,omitempty"`
}
type developer struct {
	model           runtime.ModelInterface
	epoch           string
	ordinary, slots chan struct{}
	mu              sync.Mutex
	calls           map[string]*devOperation
	controls        map[string]string
}

func DevHandler(model runtime.ModelInterface, token string) (http.Handler, error) {
	if len(token) != 64 || !keyPattern.MatchString(token) {
		return nil, errors.New("invalid_dev_token")
	}
	d := &developer{model: model, epoch: nonce(), ordinary: make(chan struct{}, 8), slots: make(chan struct{}, 2), calls: make(map[string]*devOperation), controls: make(map[string]string)}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Origin") != "" || r.Header.Get("Cookie") != "" || len(r.Header.Values("Authorization")) != 1 || subtle.ConstantTimeCompare([]byte(r.Header.Get("Authorization")), []byte("Bearer "+token)) != 1 {
			reject(w, 401, "developer_required")
			return
		}
		if r.Method == "GET" && r.URL.Path == "/health" {
			reply(w, 200, map[string]any{"version": 1, "epoch": d.epoch, "mode": "developer", "persistent": false})
			return
		}
		if r.Method != "POST" {
			reject(w, 404, "unknown_route")
			return
		}
		if r.URL.Path == "/dev/control" {
			d.control(w, r)
			return
		}
		if r.URL.Path != "/dev/invoke" {
			reject(w, 404, "unknown_route")
			return
		}
		select {
		case d.ordinary <- struct{}{}:
			defer func() { <-d.ordinary }()
		default:
			reject(w, 429, "busy")
			return
		}
		d.invoke(w, r)
	}), nil
}

func (d *developer) control(w http.ResponseWriter, r *http.Request) {
	var c struct {
		Version        int
		Action, Target string
	}
	if !decode(w, r, &c, "version", "action", "target") {
		return
	}
	if c.Version != 1 || c.Action != "cancel" {
		reject(w, 422, "invalid_control")
		return
	}
	key := r.Header.Get("Idempotency-Key")
	d.mu.Lock()
	op := d.calls[c.Target]
	old, exists := d.controls[key]
	status := 200
	switch {
	case exists && old != c.Target:
		status = 409
	case exists:
	case !strings.HasPrefix(key, d.epoch+".") || op == nil:
		status = 404
	case op.scope == nil:
		status = 409
	case len(d.controls) >= 1024:
		status = 429
	default:
		d.controls[key] = c.Target
		op.scope.CancelUser()
	}
	d.mu.Unlock()
	if status != 200 {
		reject(w, status, "control_rejected")
		return
	}
	reply(w, 200, event{Version: 1, Kind: "stop_requested"})
}

func (d *developer) invoke(w http.ResponseWriter, r *http.Request) {
	var in struct {
		Version int
		Text    string
	}
	if !decode(w, r, &in, "version", "text") {
		return
	}
	key := r.Header.Get("Idempotency-Key")
	if in.Version != 1 || strings.TrimSpace(in.Text) == "" || len(in.Text) > runtime.MaxInputBytes {
		reject(w, 422, "invalid_invocation")
		return
	}
	if !strings.HasPrefix(key, d.epoch+".") {
		reject(w, 409, "stale_epoch")
		return
	}
	sum := sha256.Sum256([]byte(in.Text))
	d.mu.Lock()
	if old := d.calls[key]; old != nil {
		result, same := old.result, old.digest == sum
		d.mu.Unlock()
		if !same {
			reject(w, 409, "key_conflict")
			return
		}
		reply(w, 200, result)
		return
	}
	if len(d.calls) >= 1024 || len(d.slots) == cap(d.slots) {
		d.mu.Unlock()
		reject(w, 429, "capacity")
		return
	}
	d.slots <- struct{}{}
	scope := runtime.NewCancellationScope(r.Context(), time.Now().Add(45*time.Second))
	op := &devOperation{sum, scope, event{Version: 1, Kind: "running"}}
	d.calls[key] = op
	d.mu.Unlock()
	defer func() { scope.Close(); <-d.slots }()
	w.Header().Set("Content-Type", "application/x-ndjson")
	rc := http.NewResponseController(w)
	write := func(e event) error {
		if err := rc.SetWriteDeadline(time.Now().Add(3 * time.Second)); err != nil {
			return err
		}
		if err := json.NewEncoder(w).Encode(e); err != nil {
			return err
		}
		return rc.Flush()
	}
	var end runtime.ModelEnd
	err := write(op.result)
	if err == nil {
		end, err = runtime.Invoke(scope.Context(), d.model, runtime.DevInvocation{Actor: "local-developer", Version: 1, Key: key, Text: in.Text}, func(delta runtime.ModelDelta) error {
			return write(event{Version: 1, Kind: "text", Text: delta.Text})
		})
	}
	result := event{Version: 1, Kind: "completed", Request: end.RequestID, Provider: end.ProviderRequestID, Usage: &end.Usage}
	if err != nil {
		result.Kind = "outcome_unknown"
	}
	d.mu.Lock()
	if scope.Reason() != runtime.TerminationNone {
		result.Kind = "stopped_outcome_unknown"
	}
	op.scope = nil
	op.result = result
	d.mu.Unlock()
	if err := write(result); err != nil {
		return
	}
}

var webAsset = regexp.MustCompile("^/assets/[A-Za-z0-9_-]+[.](css|js|svg)$")

func Serve(ctx context.Context, cfg runtime.DevConfig, model runtime.ModelInterface, log io.Writer) error {
	var assets *os.Root
	var handler http.Handler
	if cfg.Database != nil {
		c, err := openCustomers(ctx, cfg.Database, cfg.Dispatch, model)
		if err != nil {
			return err
		}
		defer c.close()
		handler = c
		if web := os.Getenv("HISUDA_WEB_ROOT"); web != "" {
			assets, err = os.OpenRoot(web)
			if err != nil {
				return errors.New("web_root_unavailable")
			}
			defer assets.Close()
			if _, err = assets.Stat("index.html"); err != nil {
				return errors.New("web_build_required")
			}
		}
	} else {
		h, err := DevHandler(model, os.Getenv("HISUDA_DEV_TOKEN"))
		if err != nil {
			return err
		}
		handler = h
	}
	pair, err := tls.LoadX509KeyPair(os.Getenv("HISUDA_TLS_CERT"), os.Getenv("HISUDA_TLS_KEY"))
	if err != nil {
		return errors.New("tls_config_required")
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:8000")
	if err != nil {
		return errors.New("listen_failed")
	}
	httpd := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-Request-ID", nonce())
		cursor := strings.HasSuffix(r.URL.Path, "/events") && strings.HasPrefix(r.URL.RawQuery, "last_event_id=") && !strings.Contains(r.URL.RawQuery, "&")
		market := r.Method == "GET" && r.URL.Path == "/api/catalog/plans" && planMarket.MatchString(r.URL.RawQuery)
		// 只为已注册的应用回调放行精确查询串。其他 API 保持原限制。
		customer, _ := handler.(*customers)
		if r.Host != "localhost:8000" || r.URL.RawQuery != "" && !cursor && !market && !customer.appRedirect(r, nil) || r.TLS == nil {
			reject(w, 403, "origin_rejected")
			return
		}
		if assets != nil && r.Method == "GET" && (r.URL.Path == "/" || webAsset.MatchString(r.URL.Path)) {
			name := strings.TrimPrefix(r.URL.Path, "/")
			if name == "" {
				name = "index.html"
			}
			w.Header().Set("Content-Security-Policy", "default-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; media-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
			w.Header().Set("X-Content-Type-Options", "nosniff")
			http.ServeFileFS(w, r, assets.FS(), name)
			return
		}
		handler.ServeHTTP(w, r)
	}), TLSConfig: &tls.Config{Certificates: []tls.Certificate{pair}, MinVersion: tls.VersionTLS13}, ReadHeaderTimeout: 3 * time.Second, ReadTimeout: 5 * time.Second, WriteTimeout: 50 * time.Second, IdleTimeout: 15 * time.Second, MaxHeaderBytes: 8192}
	if c, ok := handler.(*customers); ok {
		defer c.start(ctx)()
	}
	done := make(chan error, 1)
	go func() { done <- httpd.ServeTLS(ln, "", "") }()
	if _, err = io.WriteString(log, "listening https://localhost:8000\n"); err != nil {
		return errors.Join(err, httpd.Close())
	}
	select {
	case <-ctx.Done():
		limit, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if err = httpd.Shutdown(limit); err != nil {
			return errors.Join(err, httpd.Close())
		}
		return nil
	case <-done:
		return errors.New("http_server_stopped")
	}
}
