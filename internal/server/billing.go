package server

import (
	"context"
	"errors"
	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/jackc/pgx/v5/pgxpool"
	"time"
)

// Reconcile uses original receipts only. No credential or model transport is needed.
func Reconcile(ctx context.Context, d *runtime.Database, request string) (string, error) {
	cfg, err := d.Connection("hisuda_api")
	if err != nil {
		return "", err
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	pool, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		return "", errors.New("billing_pool")
	}
	defer pool.Close()
	var state string
	if err = pool.QueryRow(ctx, "select app.reconcile_model($1::text::uuid)", request).Scan(&state); err != nil {
		return "", errors.New("reconciliation_unconfirmed")
	}
	return state, nil
}
