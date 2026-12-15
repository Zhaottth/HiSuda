package runtime

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/pelletier/go-toml/v2"
	"io"
	"os"
	"sync"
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

// One pinned physical connection owns the local writer lock. A failed write
// poisons this view until a new connection reloads committed facts.
type historyStore struct {
	pool            *pgxpool.Pool
	conn            *pgxpool.Conn
	mu              sync.Mutex
	epoch, revision int64
	failed          bool
}

var errInputReplay = errors.New("input_replayed")

type fact struct {
	Kind    string   `json:"kind"`
	Input   string   `json:"input,omitempty"`
	Mode    string   `json:"mode,omitempty"`
	Request string   `json:"request,omitempty"`
	Call    string   `json:"call,omitempty"`
	State   string   `json:"state,omitempty"`
	Inputs  []string `json:"inputs,omitempty"`
	Message *Message `json:"message,omitempty"`
}

func (f fact) key() string {
	if f.Kind == "user_input" {
		return "input/" + f.Input
	}
	return f.Kind + "/" + f.Request + "/" + f.Call
}
func (s *historyStore) close() {
	if s.conn != nil {
		s.conn.Release()
	}
	s.pool.Close()
}
func openAgent(ctx context.Context, d *Database, model ModelInterface) (*AgentState, error) {
	c, e := d.Connection("hisuda_runtime")
	if e != nil {
		return nil, e
	}
	p, e := pgxpool.NewWithConfig(ctx, c)
	if e != nil {
		return nil, errors.New("history_pool")
	}
	s := &historyStore{pool: p}
	a := NewAgent(model)
	s.conn, e = p.Acquire(ctx)
	if e == nil {
		e = s.conn.QueryRow(ctx, "select * from run.open_main()").Scan(&a.sessionID, &s.epoch, &s.revision)
	}
	if e != nil {
		s.close()
		return nil, dbFailure("open_main", e)
	}
	if e = s.load(ctx, a); e != nil {
		s.close()
		return nil, e
	}
	a.store = s
	a.steering.store = s
	return a, nil
}
func dbFailure(op string, e error) error {
	var pg *pgconn.PgError
	if errors.As(e, &pg) {
		return fmt.Errorf("%s: SQLSTATE %s", op, pg.Code)
	}
	return fmt.Errorf("%s: connection_or_commit_unknown", op)
}
func (s *historyStore) append(ctx context.Context, f fact) (bool, error) {
	if s == nil {
		return false, nil
	}
	payload, e := json.Marshal(f)
	if e != nil {
		return false, errors.New("invalid_history_body")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.failed {
		return false, errors.New("history_reload_required")
	}
	var rev int64
	var replay bool
	// A single statement is the entire transaction. Scan includes command completion.
	e = s.conn.QueryRow(ctx, "select * from run.append_history($1,$2,$3,$4)", s.epoch, s.revision, f.key(), payload).Scan(&rev, &replay)
	if e != nil {
		s.failed = true
		return false, dbFailure("append_history", e)
	}
	if !replay {
		s.revision = rev
	}
	return replay, nil
}
func (s *historyStore) record(f fact) error {
	if s == nil {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	replay, e := s.append(ctx, f)
	if e != nil {
		return e
	}
	if replay {
		return errors.New("history_already_committed")
	}
	return nil
}
func (s *historyStore) load(ctx context.Context, a *AgentState) error {
	rows, e := s.conn.Query(ctx, "select * from run.read_main()")
	if e != nil {
		return dbFailure("read_main", e)
	}
	defer rows.Close()
	var seq, head int64
	var watermarks []byte
	for rows.Next() {
		var n, parent int64
		var key string
		var data []byte
		var valid bool
		var f fact
		if e = rows.Scan(&n, &parent, &key, &data, &valid, &watermarks, &head); e != nil {
			return dbFailure("history_row", e)
		}
		seq++
		if !valid || seq != n || parent >= n || json.Unmarshal(data, &f) != nil || f.key() != key {
			return errors.New("history_corrupt")
		}
		if f.Kind == "control" {
			continue
		}
		if f.Message == nil {
			return errors.New("history_message_missing")
		}
		if f.Kind == "user_input" {
			item, _, err := a.steering.Enqueue(f.Input, f.Message.Content)
			if err != nil {
				return err
			}
			a.steering.drain()
			a.appendInput(item)
		} else {
			a.appendEntry(Entry{RequestID: f.Request, Message: *f.Message, Interrupted: f.State == "interrupted"})
		}
	}
	if rows.Err() != nil {
		return dbFailure("history_read", rows.Err())
	}
	if seq+1 != s.revision {
		return errors.New("history_head_mismatch")
	}
	if seq > 0 {
		var w struct {
			Received             int
			Projected, Processed []string
		}
		if head != seq+1 || json.Unmarshal(watermarks, &w) != nil || w.Received != len(a.steering.seen) {
			return errors.New("history_watermark_invalid")
		}
		a.steering.markProjected(w.Projected)
		a.steering.markProcessed(w.Processed)
		if len(a.Watermarks().PendingIDs) > 0 {
			return errors.New("pending_input_requires_recovery")
		}
	}
	return nil
}
