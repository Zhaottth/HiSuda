package runtime

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/pelletier/go-toml/v2"
)

type DevConfig struct {
	Dispatch Dispatch `toml:"dispatch"`
	Models   struct {
		Version string `toml:"config_version"`
		Key     string `toml:"key_ref"`
	} `toml:"models"`
	Database *Database `toml:"database"`
}

// 仅隔离测试注入的验签端，按渠道和用途分别注册，不能由 TOML 打开。
type IdentityChannel struct {
	Issuer, Audience string
	Start            func(context.Context, string, string, string) error
	Verify           func(context.Context, string, string) (IdentityAssertion, error)
}
type IdentityAssertion struct{ Issuer, Audience, Subject, Nonce, Email string }

// 只允许服务端显式注入隔离档案，不能用 TOML 或客户端 URL 开通。
type RemoteProfile struct {
	Endpoint, Protocol, Issuer, ClientID, Redirect string
	Scopes                                         []string
}
type RemoteConfig struct {
	Profiles map[string]RemoteProfile
	Key      [32]byte
	Stopped  func() bool
}

type Database struct {
	TestRemote      *RemoteConfig              `toml:"-"`
	TestChannels    map[string]IdentityChannel `toml:"-"`
	TestSharedRooms bool                       `toml:"-"`
	Computer        ComputerFactory            `toml:"-"`
	ComputerModel   ModelInterface             `toml:"-"`
	CaptureChild    ChildReader                `toml:"-"`
	AsyncMultiply   StartMultiply              `toml:"-"`
	policy          Dispatch
	DevBot          string `toml:"dev_bot"`
	Environment     string `toml:"environment"`
	Migration       string `toml:"migration"`
	App             string `toml:"app"`
	Run             string `toml:"run"`
	Port            uint16 `toml:"port"`
	Apps            int32  `toml:"app_limit"`
	Runs            int32  `toml:"run_limit"`
	Total           int32  `toml:"total_limit"`
	Connect         int    `toml:"connect_seconds"`
	Statement       int    `toml:"statement_seconds"`
	Lock            int    `toml:"lock_seconds"`
	Transaction     int    `toml:"transaction_seconds"`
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
	if c.Database != nil {
		if !c.Dispatch.valid() {
			return DevConfig{}, errors.New("invalid_dispatch")
		}
		c.Database.policy = c.Dispatch
	}
	return c, nil
}

func (d *Database) valid() bool {
	return d.Environment == "development" && d.Port >= 1024 &&
		d.Migration == "env:HISUDA_MIGRATION_PASSWORD" && d.App == "env:HISUDA_API_PASSWORD" && d.Run == "env:HISUDA_RUNTIME_PASSWORD" &&
		d.Apps > 0 && d.Apps <= 32 && d.Runs >= 2 && d.Runs <= 32 &&
		d.Total >= d.Apps+d.Runs+1 && d.Total <= 64 &&
		d.Connect >= 1 && d.Connect <= 10 && d.Lock >= 1 && d.Lock <= d.Statement && d.Statement <= d.Transaction && d.Transaction <= 30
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
	c.ConnConfig.RuntimeParams = map[string]string{
		"statement_timeout":                   fmt.Sprint(d.Statement * 1000),
		"lock_timeout":                        fmt.Sprint(d.Lock * 1000),
		"transaction_timeout":                 fmt.Sprint(d.Transaction * 1000),
		"idle_in_transaction_session_timeout": fmt.Sprint(d.Statement * 1000),
		"search_path":                         "public", "timezone": "UTC",
	}
	if d.DevBot != "" {
		c.ConnConfig.RuntimeParams["hisuda.dev_bot"] = d.DevBot
	}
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

type historyStore struct {
	child             bool
	notify            func()
	unsent            *fact
	late              sync.WaitGroup
	control           sync.Mutex
	active            string
	started           func(string, string)
	stopScan          func()
	policy            Dispatch
	pool              *pgxpool.Pool
	worker, run, root string
	generation        int64
	mu                sync.Mutex
	epoch, revision   int64
	failed            bool
	yielded           bool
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
	s.end("interrupted")
	if s.stopScan != nil {
		s.stopScan()
	}
	s.late.Wait()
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
	s := &historyStore{pool: p, policy: d.policy}
	a := NewAgent(model)
	s.worker = newID()
	e = p.QueryRow(ctx, "select * from run.open_main()").Scan(&a.sessionID, &s.epoch, &s.revision)
	if e != nil {
		s.close()
		return nil, dbFailure("open_main", e)
	}
	s.stopScan = s.scan(ctx)
	if e = s.load(ctx, a); e != nil {
		_, _ = p.Exec(ctx, "select run.reconcile()")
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
	if f.Kind == "user_input" {
		var ev *string
		var replay bool
		e = s.pool.QueryRow(ctx, "select * from run.submit_input($1,$2,$3,$4,$5)", payload, optional(s.run), s.worker, s.generation, s.policy).Scan(&ev, &replay)
		if e != nil {
			return false, dbFailure("submit", e)
		}
		if replay {
			return true, nil
		}
		return false, s.admit(ctx, *ev, "")
	}
	e = s.pool.QueryRow(ctx, "select run.append_history($1,$2,$3,$4,$5,$6)", s.run, s.worker, s.generation, s.revision, f.key(), payload).Scan(&s.revision)
	if e != nil {
		s.failed = true
		return false, dbFailure("append", e)
	}
	return false, nil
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
		return errInputReplay
	}
	return nil
}

func (s *historyStore) load(ctx context.Context, a *AgentState) error {
	// All pages must describe one snapshot, including suppressions and
	// deletion epochs. Do not hold the read transaction across model work.
	return pgx.BeginTxFunc(ctx, s.pool, pgx.TxOptions{IsoLevel: pgx.RepeatableRead}, func(tx pgx.Tx) error {
		var suppressed []string
		if err := tx.QueryRow(ctx, "select run.suppressed()").Scan(&suppressed); err != nil {
			return dbFailure("suppressed", err)
		}
		for _, id := range suppressed {
			a.steering.stopped[id] = true
		}
		var seq, head int64
		r := recovery{modes: make(map[string]string), requests: make(map[string]bool)}
		var watermarks []byte
		stoppedRequests := map[string]bool{}
		for {
			before := seq
			rows, e := tx.Query(ctx, "select * from run.read_range($1,$2)", seq, s.revision)
			if e != nil {
				return dbFailure("read_range", e)
			}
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
					for _, id := range f.Inputs {
						if a.steering.stopped[id] {
							stoppedRequests[f.Request] = true
							a.steering.markProjected(f.Inputs)
							break
						}
					}
				}
				if stoppedRequests[f.Request] {
					continue
				}
				if err := r.consume(a, f, n, parent); err != nil {
					return fmt.Errorf("history seq %d: %w", n, err)
				}
			}
			if rows.Err() != nil {
				return dbFailure("history_read", rows.Err())
			}
			if seq+1 >= s.revision || seq == before {
				break
			}
		}
		if seq+1 != s.revision {
			return errors.New("history_head_mismatch")
		}
		if seq == 0 {
			return nil
		}
		if head != seq+1 {
			return errors.New("history_head_invalid")
		}
		if r.call != nil {
			var safe bool
			if err := tx.QueryRow(ctx, "select run.unsent_call($1,$2)", r.request, r.call.Call).Scan(&safe); err != nil {
				return dbFailure("unsent_check", err)
			}
			if safe {
				s.unsent = r.call
				r.call = nil
				r.request = ""
			}
		}
		return r.finish(a, watermarks)
	})
}

// DMs owns the bounded runtime pool in the customer process. Picking and
// admission are distinct transactions. No HTTP caller selects an event.
type DMs struct {
	delegationReady bool
	computer        ComputerFactory
	computerModel   ModelInterface
	captureChild    ChildReader
	childReady      bool
	inspectReady    bool
	startMultiply   StartMultiply
	callbacks       sync.WaitGroup
	signalRoom      func(string)
	pool            *pgxpool.Pool
	model           ModelInterface
	policy          Dispatch
	account         string
	frames          bool
}

func OpenDMs(ctx context.Context, d *Database, model ModelInterface, frames bool, signalRoom func(string)) (*DMs, error) {
	c, err := d.Connection("hisuda_runtime")
	if err != nil {
		return nil, err
	}
	key := strings.TrimSpace(os.Getenv(DevKey))
	if key == "" || c.MaxConns < 2 || model == nil || os.Getenv("HISUDA_DEV_TOOLS") != "" {
		return nil, errors.New("invalid_dm_configuration")
	}
	p, err := pgxpool.NewWithConfig(ctx, c)
	if err != nil {
		return nil, dbFailure("dm_pool", err)
	}
	if err = p.Ping(ctx); err != nil {
		p.Close()
		return nil, dbFailure("dm_connection", err)
	}
	var childReady, inspectReady, delegationReady bool
	if err = p.QueryRow(ctx, "select to_regprocedure('run.reap_child()') is not null,to_regprocedure('app.start_inspection(uuid,text,jsonb)') is not null,to_regprocedure('app.reap_delegations()') is not null").Scan(&childReady, &inspectReady, &delegationReady); err != nil {
		p.Close()
		return nil, dbFailure("child_schema", err)
	}
	return &DMs{computer: d.Computer, computerModel: d.ComputerModel, delegationReady: delegationReady, inspectReady: inspectReady, captureChild: d.CaptureChild, childReady: childReady, signalRoom: signalRoom, pool: p, model: model, policy: d.policy, account: DevAccount(key), frames: frames, startMultiply: d.AsyncMultiply}, nil
}
func (d *DMs) Close()          { d.callbacks.Wait(); d.pool.Close() }
func (d *DMs) Account() string { return d.account }
func (d *DMs) Process(ctx context.Context) error {
	if _, err := d.pool.Exec(ctx, "select run.check_tasks()"); err != nil {
		return dbFailure("task_check", err)
	}
	s := &historyStore{pool: d.pool, worker: newID(), policy: d.policy}
	var event *string
	var generation int64
	var reason string
	err := s.pool.QueryRow(ctx, `select event_id::text,generation,reason from run.pick(null,$1,$2::jsonb||'{"DM":true,"TurnVersion":2}')`, s.worker, s.policy).Scan(&event, &generation, &reason)
	if err != nil {
		return dbFailure("dm_claim", err)
	}
	if generation == 0 {
		return nil
	}
	a := NewAgent(d.model)
	var data []byte
	err = s.pool.QueryRow(ctx, "select * from run.admit_dm($1,$2,$3,$4)", *event, s.worker, generation, d.account).Scan(&s.run, &s.root, &s.generation, &s.revision, &a.sessionID, &data)
	if errors.Is(err, pgx.ErrNoRows) {
		// 未准入也可能是让位给已排队的私聊，具体原因由持久事件记录。
		return errors.New("dm_not_admitted")
	}
	if err != nil {
		return dbFailure("dm_admit", err)
	}
	var m dmManifest
	if json.Unmarshal(data, &m) != nil || m.Source.Session != a.sessionID || m.Source.ID == "" || len(m.Sources) == 0 || m.IndexText == "" || m.TurnText == "" {
		return errors.Join(errors.New("invalid_dm_manifest"), s.end("failed"))
	}
	// Admission already committed the input. Use a fresh in-memory projection
	// without re-submitting it through the developer queue.
	s.notify = func() { d.signalRoom(m.Source.Room) }
	defer s.notify()
	// 群先核完整 SendMessage，再决定是否为独立 Pass，避免发布半个词。
	m.frames = d.frames && !m.Source.Group && !m.Planning && !m.Work && !m.Resume && m.Target == "" &&
		(m.Decision || len(m.groupChoices()) == 0)
	m.Computer = m.Computer && d.computer != nil && d.computerModel != nil && len(m.Sources) == 1 && !m.Source.Group
	m.host = d
	a.store, a.dm, a.inputKey = s, &m, m.Source.ID
	a.tool, a.toolsEnabled = m.sendTool(), true
	if m.Planning {
		a.tool = registerPlan()
	}
	if m.Work || m.Planning {
		if d.startMultiply == nil {
			return errors.Join(errors.New("async_tool_unavailable"), s.end("failed"))
		}
		if m.Work {
			a.tool = asyncMultiplyTool()
		}
	}
	_, err = a.RunAgent(ctx, m.Body, TurnContext{}, nil)
	return errors.Join(err, s.end("interrupted"))
}

func (d *DMs) takePrediction(ctx context.Context, worker string) (*ModelRequest, error) {
	var ev *string
	var gen int64
	var reason string
	err := d.pool.QueryRow(ctx, `select event_id::text,generation,reason from run.pick(null,$1,$2::jsonb||'{"DM":true,"Prediction":true}')`, worker, d.policy).Scan(&ev, &gen, &reason)
	if err != nil {
		return nil, dbFailure("prediction_claim", err)
	}
	if gen == 0 || ev == nil {
		return nil, nil
	}
	var data []byte
	if err = d.pool.QueryRow(ctx, "select app.start_prediction($1,$2,$3,$4,$5)", *ev, worker, gen, d.account, d.policy).Scan(&data); err != nil {
		return nil, dbFailure("prediction_dispatch", err)
	}
	if data == nil {
		return nil, nil
	}
	var spec ModelSpec
	if json.Unmarshal(data, &spec) != nil || spec.Purpose != predictionPurpose || spec.Account != d.account ||
		spec.ModelRef != DevModel || spec.ModelConfigVersion != DevVersion || spec.OutputLimit != 128 || spec.OutputMode != "text" ||
		len(spec.ToolSpecs) != 0 || len(spec.Messages) < 3 || len(spec.Messages) > 7 || len(spec.Messages)%2 == 0 ||
		spec.Messages[0].Role != "system" || len(spec.InputIDs) != 2 || spec.SourceSnapshotRef == "" || spec.RequestID == "" ||
		spec.RootID == "" || spec.RunID == "" || spec.Deadline.IsZero() {
		return nil, errors.New("prediction_manifest_rejected")
	}
	return sealedPrediction(spec), nil
}
func (d *DMs) predictionLive(ctx context.Context, rid, worker string) (bool, error) {
	var ok bool
	if err := d.pool.QueryRow(ctx, "select app.prediction_live($1,$2)", rid, worker).Scan(&ok); err != nil {
		return false, dbFailure("prediction_authority", err)
	}
	return ok, nil
}
func (d *DMs) finishPrediction(rid, worker string, proof map[string]any, question, reason string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_, err := d.pool.Exec(ctx, "select app.finish_prediction($1,$2,$3,$4,$5)", rid, worker, proof, optional(question), reason)
	if err != nil {
		return dbFailure("prediction_receipt", err)
	}
	return nil
}

func (s *historyStore) contextWindow(ctx context.Context) (contextWindow, error) {
	var raw []byte
	var w contextWindow
	if err := s.pool.QueryRow(ctx, "select run.read_context($1,$2,$3)", s.run, s.worker, s.generation).Scan(&raw); err != nil {
		return w, dbFailure("read_context", err)
	}
	if raw != nil && (json.Unmarshal(raw, &w) != nil || len(w.Digest) != 64 || len(w.Messages)%2 != 0 || len(w.Prefix) > 1) {
		return w, errors.New("invalid_context_material")
	}
	return w, nil
}

func (s *historyStore) installPrefix(ctx context.Context, req, text string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, err := s.pool.Exec(ctx, "select run.install_prefix($1,$2,$3,$4,$5,$6)", s.run, s.worker, s.generation, s.revision, req, text); err != nil {
		return dbFailure("install_prefix", err)
	}
	return nil
}
