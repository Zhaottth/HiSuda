package server

import (
	"context"
	"errors"
	"net/http"
	"os"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

type customers struct {
	db        *pgxpool.Pool
	passwords chan struct{}
}

func openCustomers(ctx context.Context, d *runtime.Database) (*customers, error) {
	if os.Getenv(runtime.DevKey) != "" || os.Getenv("HISUDA_DEV_TOKEN") != "" || os.Getenv("HISUDA_MIGRATION_PASSWORD") != "" || os.Getenv("HISUDA_RUNTIME_PASSWORD") != "" || d.DevBot != "" {
		return nil, errors.New("mixed_credentials")
	}
	cfg, err := d.Connection("hisuda_api")
	if err != nil {
		return nil, err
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
	return &customers{db, make(chan struct{}, 2)}, nil
}

func failure(w http.ResponseWriter, err error) {
	var pg *pgconn.PgError
	if errors.As(err, &pg) {
		switch pg.Code {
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
	if r.Header.Get("Authorization") != "" || (r.Method != "GET" || r.Header.Get("Origin") != "") && (len(r.Header.Values("Origin")) != 1 || r.Header.Get("Origin") != "https://localhost:8000") {
		reject(w, 403, "origin_rejected")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	r = r.WithContext(ctx)
	switch r.Method + " " + r.URL.Path {
	case "GET /health":
		var ready bool
		if err := c.db.QueryRow(ctx, "select app.customer_ready()").Scan(&ready); err != nil || !ready {
			reject(w, 503, "database_unavailable")
			return
		}
		reply(w, 200, map[string]any{"version": 1, "mode": "customer", "password": "available", "sms": "unconfigured", "oauth": "unconfigured", "inference": false})
		return
	case "POST /api/auth/challenges":
		c.challenge(w, r)
		return
	case "POST /api/auth/password":
		c.password(w, r)
		return
	}
	cookies := r.CookiesNamed(sessionCookie)
	if len(cookies) != 1 || len(cookies[0].Value) != 64 {
		reject(w, 401, "login_required")
		return
	}
	token := digest(cookies[0].Value)
	if r.Method == "POST" && r.URL.Path == "/api/auth/logout" {
		var body struct{ Version int }
		if !decode(w, r, &body, "version") {
			return
		}
		if body.Version != 1 {
			reject(w, 422, "invalid_version")
			return
		}
		if _, err := c.db.Exec(ctx, "select app.logout($1)", token); err != nil {
			failure(w, err)
			return
		}
		http.SetCookie(w, cookie("", -1))
		reply(w, 200, map[string]any{"version": 1, "revoked": true})
		return
	}
	c.bots(w, r, token)
}
