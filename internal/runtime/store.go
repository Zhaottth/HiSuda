package runtime

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/pelletier/go-toml/v2"
	"io"
	"os"
	"time"
)

type DevConfig struct {
	Models struct {
		Version string `toml:"config_version"`
		Key     string `toml:"key_ref"`
	} `toml:"models"`
	Database *Database `toml:"database"`
}
type Database struct {
	Environment string `toml:"environment"`
	Migration   string `toml:"migration"`
	App         string `toml:"app"`
	Run         string `toml:"run"`
	Port        uint16 `toml:"port"`
	Apps        int32  `toml:"app_limit"`
	Runs        int32  `toml:"run_limit"`
	Total       int32  `toml:"total_limit"`
	Connect     int    `toml:"connect_seconds"`
	Statement   int    `toml:"statement_seconds"`
	Lock        int    `toml:"lock_seconds"`
	Transaction int    `toml:"transaction_seconds"`
}

func ReadDevConfig(path string) (DevConfig, error) {
	var c DevConfig
	f, e := os.Open(path)
	if e != nil {
		return c, &ModelError{"missing_config"}
	}
	defer f.Close()
	b, e := io.ReadAll(io.LimitReader(f, 4097))
	if e != nil || len(b) > 4096 || toml.NewDecoder(bytes.NewReader(b)).DisallowUnknownFields().Decode(&c) != nil ||
		c.Models.Version != DevVersion || c.Models.Key != "env:"+DevKey || c.Database != nil && !c.Database.valid() {
		return DevConfig{}, &ModelError{"invalid_config"}
	}
	return c, nil
}
func (d *Database) valid() bool {
	return d.Environment == "development" && d.Port >= 1024 && d.Migration == "env:HISUDA_MIGRATION_PASSWORD" && d.App == "env:HISUDA_API_PASSWORD" && d.Run == "env:HISUDA_RUNTIME_PASSWORD" &&
		d.Apps > 0 && d.Apps <= 32 && d.Runs > 0 && d.Runs <= 32 && d.Total >= d.Apps+d.Runs+1 && d.Total <= 64 && d.Connect >= 1 && d.Connect <= 10 && d.Lock >= 1 && d.Lock <= d.Statement && d.Statement <= d.Transaction && d.Transaction <= 30
}
func (d *Database) Connection(role string) (*pgxpool.Config, error) {
	if d == nil || !d.valid() {
		return nil, errors.New("database_config_required")
	}
	ref, limit := d.Run, d.Runs
	switch role {
	case "hisuda_api":
		ref, limit = d.App, d.Apps
	case "hisuda_runtime":
	case "hisuda_migrator":
		ref, limit = d.Migration, 1
	default:
		return nil, errors.New("invalid_database_role")
	}
	pass := os.Getenv(ref[4:])
	if pass == "" || os.Getenv("PGSERVICE") != "" || os.Getenv("PGHOSTADDR") != "" {
		return nil, errors.New("invalid_database_environment")
	}
	c, e := pgxpool.ParseConfig(fmt.Sprintf("host=127.0.0.1 port=%d dbname=hisuda_test user=%s sslmode=disable", d.Port, role))
	if e != nil {
		return nil, errors.New("database_config_failed")
	}
	c.MaxConns = limit
	c.ConnConfig.Password = pass
	c.ConnConfig.ConnectTimeout = time.Duration(d.Connect) * time.Second
	c.ConnConfig.RuntimeParams = map[string]string{"statement_timeout": fmt.Sprint(d.Statement * 1000), "lock_timeout": fmt.Sprint(d.Lock * 1000), "transaction_timeout": fmt.Sprint(d.Transaction * 1000), "idle_in_transaction_session_timeout": fmt.Sprint(d.Statement * 1000), "search_path": "public", "timezone": "UTC"}
	c.AfterConnect = func(ctx context.Context, conn *pgx.Conn) error {
		var ok bool
		err := conn.QueryRow(ctx, `select session_user=$1 and current_user=session_user and current_database()='hisuda_test'
 and shobj_description(d.oid,'pg_database')='hisuda v2 isolated test'
 and pg_get_userbyid(d.datdba)='hisuda_owner' and inet_server_addr()='127.0.0.1'
 and current_setting('server_version_num')::int/10000=18
 and not (r.rolsuper or r.rolbypassrls or r.rolcreatedb or r.rolcreaterole or r.rolreplication)
 and (session_user='hisuda_migrator' or (not exists(select from pg_auth_members where member=r.oid)
 and not has_database_privilege(current_database(),'CREATE,TEMP')
 and not exists(select from pg_namespace where has_schema_privilege(oid,'CREATE'))))
 from pg_database d,pg_roles r where d.datname=current_database() and r.rolname=session_user`, role).Scan(&ok)
		if err != nil || !ok {
			return errors.New("database_identity_rejected")
		}
		return nil
	}
	return c, nil
}
