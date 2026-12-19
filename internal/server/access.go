package server

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

type customers struct {
	remote           *runtime.RemoteConfig
	channels         map[string]runtime.IdentityChannel
	shared           runtime.ModelInterface
	skyReady         bool
	boxes            *boxEndpoint
	dm               *runtime.DMs
	messagesReady    chan struct{}
	predictionsReady chan struct{}
	events           sync.Map
	desktopActions   sync.Map
	demos            sync.Map
	streams          chan struct{}
	control, worker  *pgxpool.Pool
	dir              *os.Root
	volume           *os.Root
	transfers        chan struct{}
	policy           runtime.Dispatch
	wake             chan struct{}
	db               *pgxpool.Pool
	passwords        chan struct{}
}

func openCustomers(ctx context.Context, d *runtime.Database, p runtime.Dispatch, model runtime.ModelInterface) (*customers, error) {
	mode := os.Getenv("HISUDA_DM_MODE")
	if mode != "" && mode != "publish_complete" && mode != "publish_frames" {
		return nil, errors.New("invalid_dm_mode")
	}
	if mode == "" && (os.Getenv(runtime.DevKey) != "" || os.Getenv("HISUDA_RUNTIME_PASSWORD") != "") || os.Getenv("HISUDA_DEV_TOKEN") != "" || os.Getenv("HISUDA_MIGRATION_PASSWORD") != "" || d.DevBot != "" {
		return nil, errors.New("mixed_credentials")
	}
	cfg, err := d.Connection("hisuda_api")
	if err != nil {
		return nil, err
	}
	boxes, err := openBoxes()
	if err != nil {
		return nil, err
	}
	path := os.Getenv("HISUDA_PROBE_DIR")
	if path != "" || boxes != nil {
		// Keep a normal customer connection available even if both background loops are waiting on SQL.
		if cfg.MaxConns < 2 {
			return nil, errors.New("probe_requires_two_app_connections")
		}
		cfg.MaxConns--
	}
	db, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		return nil, errors.New("customer_pool")
	}
	var ok bool
	if err = db.QueryRow(ctx, "select app.customer_ready()").Scan(&ok); err != nil || !ok {
		db.Close()
		return nil, errors.New("customer_database_unavailable")
	}
	// The total deployment limit includes one dedicated control connection.
	cfg = cfg.Copy()
	cfg.MaxConns = 1
	control, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		db.Close()
		return nil, errors.New("control_pool")
	}
	c := &customers{boxes: boxes, db: db, streams: make(chan struct{}, 32), control: control, passwords: make(chan struct{}, 2), policy: p, wake: make(chan struct{}, 1)}
	c.channels = d.TestChannels
	if os.Getenv("HISUDA_TEST_DIR") != "" {
		c.remote = d.TestRemote
	}
	if d.TestSharedRooms {
		c.shared = model
	}
	if path != "" || boxes != nil {
		c.worker, err = pgxpool.NewWithConfig(ctx, cfg.Copy())
		if err != nil {
			control.Close()
			db.Close()
			return nil, errors.New("product_pool")
		}
		if path != "" {
			c.dir, err = probeRoot(path)
		}
		if err != nil {
			c.worker.Close()
			control.Close()
			db.Close()
			return nil, err
		}
	}
	if volume := os.Getenv("HISUDA_FILE_VOLUME"); volume != "" {
		c.volume, err = openVolume(volume)
		if err != nil {
			c.close()
			return nil, err
		}
		c.transfers = make(chan struct{}, 4)
	}
	if mode != "" {
		c.predictionsReady = make(chan struct{}, 1)
		cfgDM := *d
		if boxes != nil && cfgDM.CaptureChild == nil {
			cfgDM.CaptureChild = c.desktopSource
		}
		if boxes != nil {
			cfgDM.Computer = c.openComputer
			if cfgDM.ComputerModel == nil {
				if model := providers.HunyuanComputer(); model != nil {
					cfgDM.ComputerModel = model
				}
			}
			if v, ok := cfgDM.ComputerModel.(interface{ SkydiveReady() bool }); ok {
				c.skyReady = v.SkydiveReady()
			}
		}
		c.dm, err = runtime.OpenDMs(ctx, &cfgDM, model, mode == "publish_frames", c.signalRoom)
		if err != nil {
			c.close()
			return nil, err
		}
		c.messagesReady = make(chan struct{}, 1)
	}
	return c, nil
}

func failure(w http.ResponseWriter, err error) {
	var pg *pgconn.PgError
	if errors.As(err, &pg) {
		switch pg.Code {
		case "HS171":
			reject(w, 403, "skydive_not_entitled")
			return
		case "HS173":
			reject(w, 503, "skydive_unavailable")
			return
		case "28P01":
			reject(w, 401, "authentication_failed")
			return
		case "42501":
			reject(w, 403, "access_denied")
			return
		case "P0002":
			reject(w, 404, "not_found")
			return
		case "23505", "HS001", "HS005":
			reject(w, 409, "conflict")
			return
		case "23514", "22P02":
			reject(w, 422, "invalid_parameter")
			return
		case "HS010":
			reject(w, 410, "cursor_expired")
			return
		case "HS004":
			reject(w, 429, "limited")
			return
		}
	}
	reject(w, 503, "operation_unconfirmed")
}

const sessionCookie = "__Host-hisuda"

func cookie(token string, age int) *http.Cookie {
	return &http.Cookie{Name: sessionCookie, Value: token, Path: "/", Secure: true, HttpOnly: true, SameSite: http.SameSiteStrictMode, MaxAge: age}
}

func (c *customers) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method == "POST" && r.URL.Path == "/api/webhooks/automation" {
		c.automationWebhook(w, r)
		return
	}
	if r.Header.Get("Authorization") != "" || (r.Method != "GET" || r.Header.Get("Origin") != "") && (len(r.Header.Values("Origin")) != 1 || r.Header.Get("Origin") != "https://localhost:8000") {
		reject(w, 403, "origin_rejected")
		return
	}
	if r.Method == "GET" && strings.HasPrefix(r.URL.Path, "/api/devices/") && strings.HasSuffix(r.URL.Path, "/view") {
		c.desktopView(w, r)
		return
	}
	if r.Method == "GET" && strings.HasPrefix(r.URL.Path, "/api/devices/") && strings.HasSuffix(r.URL.Path, "/actions") {
		c.desktopActionsStream(w, r)
		return
	}
	if r.Method == "GET" && strings.HasSuffix(r.URL.Path, "/events") {
		parts := strings.Split(r.URL.Path, "/")
		if len(parts) == 5 && parts[1] == "api" && (parts[2] == "rooms" || parts[2] == "tasks") && uuid.MatchString(parts[3]) {
			cookies := r.CookiesNamed(sessionCookie)
			if len(cookies) != 1 || len(cookies[0].Value) != 64 {
				reject(w, 401, "login_required")
				return
			}
			c.subscribe(w, r, digest(cookies[0].Value), parts[3], parts[2] == "tasks")
			return
		}
	}
	ttl := 5 * time.Second
	if strings.HasPrefix(r.URL.Path, "/api/skydive/sessions/") || strings.HasPrefix(r.URL.Path, "/api/devices/") && strings.HasSuffix(r.URL.Path, "/demo") {
		// 仅本机视觉档案允许冷载入，设备和控制许可仍独立过期。
		ttl = 78 * time.Second
		_ = http.NewResponseController(w).SetWriteDeadline(time.Now().Add(82 * time.Second))
	}
	ctx, cancel := context.WithTimeout(r.Context(), ttl)
	defer cancel()
	r = r.WithContext(ctx)
	switch r.Method + " " + r.URL.Path {
	case "GET /health":
		var ready bool
		if err := c.db.QueryRow(ctx, "select app.customer_ready()").Scan(&ready); err != nil || !ready {
			reject(w, 503, "database_unavailable")
			return
		}
		reply(w, 200, map[string]any{"version": 1, "mode": "customer", "password": "available", "sms": "unconfigured", "oauth": "unconfigured", "inference": c.dm != nil})
		return
	case "POST /api/auth/challenges":
		c.challenge(w, r)
		return
	case "POST /api/auth/password":
		c.password(w, r)
		return
	case "POST /api/auth/links/start", "POST /api/auth/links/finish":
		c.link(w, r)
		return
	}
	cookies := r.CookiesNamed(sessionCookie)
	if len(cookies) != 1 || len(cookies[0].Value) != 64 {
		reject(w, 401, "login_required")
		return
	}
	token := digest(cookies[0].Value)
	parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/"), "/")
	w.Header().Set("Cache-Control", "no-store")
	if r.Method == "GET" && len(parts) == 4 && parts[0] == "api" && parts[1] == "account" && parts[2] == "room-history" {
		c.personalArchive(w, r, token, parts[3])
		return
	}
	if r.Method == "POST" && r.URL.Path == "/api/shared-rooms" {
		if c.shared == nil {
			reject(w, 503, "rooms_unconfigured")
			return
		}
		c.sharedRoom(w, r, token)
		return
	}
	if len(parts) == 4 && parts[0] == "api" && parts[1] == "apps" && uuid.MatchString(parts[2]) && (parts[3] == "tools" || parts[3] == "test") {
		c.appCatalog(w, r, token, parts[2], parts[3])
		return
	}
	if r.URL.Path == "/api/apps/connections" {
		c.apps(w, r, token)
		return
	}
	if len(parts) >= 2 && parts[0] == "api" && parts[1] == "skills" {
		c.skills(w, r, token, parts[2:])
		return
	}
	if len(parts) >= 4 && parts[0] == "api" && parts[1] == "skydive" && parts[2] == "sessions" && uuid.MatchString(parts[3]) {
		c.skyAction(w, r, token, parts[3:])
		return
	}
	switch r.Method + " " + r.URL.Path {
	case "GET /api/catalog/plans", "GET /api/billing/entitlements", "GET /api/billing/quotas", "POST /api/skydive/sessions":
		c.pricing(w, r, token)
		return
	}
	if r.Method == "POST" && len(parts) == 4 && parts[0] == "api" && parts[1] == "automations" && uuid.MatchString(parts[2]) && parts[3] == "disable" {
		c.disableRule(w, r, token, parts[2])
		return
	}
	if r.Method == "POST" && r.URL.Path == "/api/automations" {
		c.automation(w, r, token)
		return
	}
	if (r.Method == "POST" || r.Method == "GET") && r.URL.Path == "/api/groups" {
		c.group(w, r, token, "")
		return
	}
	if r.Method == "POST" && len(parts) == 4 && parts[0] == "api" && parts[1] == "groups" && uuid.MatchString(parts[2]) && parts[3] == "changes" {
		c.changeGroup(w, r, token, parts[2])
		return
	}
	if r.Method == "POST" && len(parts) == 4 && parts[0] == "api" && parts[1] == "rooms" && uuid.MatchString(parts[2]) && parts[3] == "reactions" {
		c.group(w, r, token, parts[2])
		return
	}
	if r.URL.Path == "/api/account" && (r.Method == "GET" || r.Method == "PATCH") {
		c.preferences(w, r, token)
		return
	}
	if r.Method == "POST" && r.URL.Path == "/api/auth/logout" {
		var body struct{ Version int }
		if !decode(w, r, &body, "version") {
			return
		}
		if body.Version != 1 {
			reject(w, 422, "invalid_version")
			return
		}
		if _, err := c.control.Exec(ctx, "select app.logout($1)", token); err != nil {
			failure(w, err)
			return
		}
		http.SetCookie(w, cookie("", -1))
		reply(w, 200, map[string]any{"version": 1, "revoked": true})
		return
	}
	if len(parts) >= 2 && parts[0] == "api" && parts[1] == "boxes" {
		c.boxCommand(w, r, token, parts[2:])
		return
	}
	if len(parts) >= 2 && parts[0] == "api" && parts[1] == "devices" {
		c.devices(w, r, token, parts[2:])
		return
	}
	if len(parts) >= 3 && parts[0] == "api" && parts[1] == "files" {
		c.files(w, r, token, parts[2:])
		return
	}
	if len(parts) == 4 && parts[0] == "api" && parts[1] == "rooms" && uuid.MatchString(parts[2]) && parts[3] == "composer-predictions" && r.Method == "POST" {
		c.requestPrediction(w, r, token, parts[2])
		return
	}
	if (len(parts) == 3 || len(parts) == 4) && parts[0] == "api" && parts[1] == "composer-predictions" && uuid.MatchString(parts[2]) {
		c.predictionStatus(w, r, token, parts)
		return
	}
	if (len(parts) == 3 || len(parts) == 4) && parts[0] == "api" && uuid.MatchString(parts[2]) {
		if parts[1] == "tasks" && len(parts) == 4 && parts[3] == "changes" && r.Method == "POST" {
			c.changeChoice(w, r, token, parts[2])
			return
		}
		if parts[1] == "tasks" {
			c.task(w, r, token, parts)
			return
		}
		if parts[1] == "approvals" && (len(parts) == 3 && r.Method == "GET" || len(parts) == 4 && parts[3] == "decision" && r.Method == "POST") {
			var answer any
			var in struct {
				Version  int
				Expected int64 `json:"expected_revision"`
				Decision string
			}
			if r.Method == "POST" {
				if !decode(w, r, &in, "version", "expected_revision", "decision") {
					return
				}
				if in.Version != 1 || in.Expected < 1 || (in.Decision != "approve" && in.Decision != "deny" && in.Decision != "renew") {
					reject(w, 422, "invalid_decision")
					return
				}
				answer = in.Decision
			}
			var result json.RawMessage
			if e := c.control.QueryRow(ctx, "select app.decide_approval($1,$2,$3,$4,$5)", token, parts[2], r.Header.Get("Idempotency-Key"), in.Expected, answer).Scan(&result); e != nil {
				failure(w, e)
				return
			}
			reply(w, 200, result)
			return
		}
		if parts[1] == "bots" && (len(parts) == 3 && r.Method == "PATCH" || len(parts) == 4 && parts[3] == "probe" && r.Method == "POST") {
			c.command(w, r, token, parts)
			return
		}
		if parts[1] == "operations" && (len(parts) == 3 && r.Method == "GET" || len(parts) == 4 && parts[3] == "cancel" && r.Method == "POST") {
			c.operation(w, r, token, parts)
			return
		}
	}
	if (len(parts) == 4 || len(parts) == 5) && parts[0] == "api" && parts[1] == "rooms" && uuid.MatchString(parts[2]) && (parts[3] == "messages" || parts[3] == "read") {
		c.messages(w, r, token, parts)
		return
	}
	c.bots(w, r, token)
}
