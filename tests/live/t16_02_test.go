package live

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/host"
	"github.com/Zhaottth/HiSuda/internal/runtime"

	"github.com/jackc/pgx/v5/pgxpool"
)

func openBoxTestPool(t *testing.T) *pgxpool.Pool {
	t.Helper()
	cfg, err := runtime.ReadDevConfig("../../deploy/dev.toml")
	check(t, err)
	dbCfg, err := cfg.Database.Connection("hisuda_api")
	check(t, err)
	pool, err := pgxpool.NewWithConfig(t.Context(), dbCfg)
	check(t, err)
	return pool
}

// 仅测试构造被禁止的挂载请求，产品客户端没有透传配置的入口。
func checkMountPolicy(t *testing.T) {
	t.Helper()
	addr, err := netip.ParseAddrPort(os.Getenv("HISUDA_TEST_CUBE_MGMT_GATEWAY"))
	check(t, err)
	if !addr.Addr().IsLoopback() {
		t.Fatal("loopback required")
	}
	roots, err := host.Trust("HISUDA_TEST_CUBE_CA")
	check(t, err)
	c := http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: roots, ServerName: host.GatewayName, MinVersion: tls.VersionTLS13}}, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	key, err := os.ReadFile(os.Getenv("HISUDA_TEST_CUBE_KEY_FILE"))
	check(t, err)
	defer clear(key)
	for _, mode := range []string{"anonymous", "mount"} {
		method := "GET"
		var raw []byte
		if mode == "mount" {
			method = "POST"
			raw, err = json.Marshal(map[string]any{"templateID": os.Getenv("HISUDA_TEST_CUBE_TEMPLATE"), "metadata": map[string]string{"host-mount": `[{"hostPath":"/data/shared/x","mountPath":"/mnt/x"}]`}})
			check(t, err)
		}
		req, err := http.NewRequestWithContext(t.Context(), method, "https://"+addr.String()+"/sandboxes", bytes.NewReader(raw))
		check(t, err)
		req.Host = host.GatewayName
		if mode == "mount" {
			req.Header.Set("X-API-Key", strings.TrimSpace(string(key)))
			req.Header.Set("Content-Type", "application/json")
		}
		r, err := c.Do(req)
		check(t, err)
		body, err := io.ReadAll(io.LimitReader(r.Body, 64<<10))
		check(t, errors.Join(err, r.Body.Close()))
		if mode == "mount" && (r.StatusCode != 400 || !bytes.Contains(body, []byte("allowed mount prefix"))) || mode == "anonymous" && r.StatusCode != 401 && r.StatusCode != 403 {
			t.Fatalf("node policy %s status %d", mode, r.StatusCode)
		}
	}
}

type boxLab struct {
	c                                          client
	bot, other, task, box, volume, cert, state string
	gen                                        int64
	args                                       []string
	stop                                       func()
	restartHost                                func()
}
type boxReceipt struct {
	host.BoxResult
	Box        string `json:"box_id"`
	Generation int64
	Created    bool
	Observed   string
}
type boxStatus struct {
	Effect string `json:"effect_id"`
	State  string
	Result boxReceipt
}

func (l *boxLab) serve(t *testing.T, mode string) {
	t.Helper()
	if l.stop != nil {
		l.stop()
	}
	dir := t.TempDir()
	l.cert = filepath.Join(dir, "cert")
	c, stop := launch(t, dir, "", append(l.args, "HISUDA_BOX_MODE="+mode)...)
	c.Jar = l.c.Jar
	l.c, l.stop = c, stop
}

// 生产入口只接收 Server 的签发身份，独立 Host 才可装配本轮测试的管理与引导凭据。
func realBox(t *testing.T, task bool) *boxLab { return configuredBox(t, task, nil) }
func configuredBox(t *testing.T, task bool, grant func(string)) *boxLab {
	t.Helper()
	return desktopFixture(t, task, grant, false)
}
func desktopFixture(t *testing.T, task bool, grant func(string), planned bool) *boxLab {
	t.Helper()
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	if os.Getenv("HISUDA_TEST_CUBE_INIT_FILE") == "" {
		t.Fatal("BLOCKED: isolated node and fresh bootstrap required")
	}
	l := &boxLab{volume: t.TempDir()}
	check(t, os.Chmod(l.volume, 0700))
	if !t.Run("identity", func(t *testing.T) {
		if !task {
			l.c = customer(t)
			l.c.register(t, random()[:18]+"@example.invalid", random())
			l.bot = l.c.create(t, random()).Bot.ID
			l.other = l.c.create(t, random()).Bot.ID
			boxGrant(t, l.bot, l.other)
			return
		}
		t.Setenv("HISUDA_FILE_VOLUME", l.volume)
		if planned {
			// 用真实任务清单投影生成 task.link，不手填编号，也不提升无清单账号的权限。
			c, _, id, _ := planProcess(t, planJSON, (&computation{}).start, func(bot string) {
				l.bot = bot
				fileGrant(t, bot)
				boxGrant(t, bot)
				grant(bot)
			})
			l.c, l.task = c, id
			return
		}
		var path string
		l.c, path, l.bot = setupWork(t, &computation{}, controlledDM{reply: workReply})
		fileGrant(t, l.bot)
		boxGrant(t, l.bot)
		fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['task.approve'],constraints=constraints||'{"approval_seconds":60}',revision=revision+1 where constraints->>'bot'='%s'`, l.bot))
		if grant != nil {
			grant(l.bot)
		}
		postText(t, l.c, path, workQuestion)
		q := " from run.tasks where owner_bot_id='" + l.bot + "'"
		waitValue(t, "select state"+q, "waiting")
		l.task = fixture(t, "select id"+q)
	}) {
		t.FailNow()
	}
	tenant := fixture(t, "select tenant_id from app.bots where id='"+l.bot+"'")
	write, ca, nc, nk, _, identity, _, _ := makeNodeIdentity(t)
	cp := write("server.pem", pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: identity.Certificate[0]}))
	pk, err := x509.MarshalPKCS8PrivateKey(identity.PrivateKey)
	check(t, err)
	kp := write("server.key", pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: pk}))
	raw, err := os.ReadFile("../../deploy/host.toml")
	check(t, err)
	cfg := write("host.toml", []byte(strings.NewReplacer("da412573-6155-44c8-93e3-43bfe4a60422", tenant, "127.0.0.1:3000", os.Getenv("HISUDA_TEST_CUBE_GATEWAY")).Replace(string(raw))))
	state := t.TempDir()
	l.state = state
	check(t, os.Chmod(state, 0700))
	var stopHost func()
	l.restartHost = func() {
		if stopHost != nil {
			stopHost()
		}
		cmd := exec.Command(filepath.Join(os.Getenv("HISUDA_TEST_DIR"), "hisuda"), "host", "--config", cfg)
		cmd.Env = []string{"HISUDA_HOST_DESKTOP=" + os.Getenv("HISUDA_TEST_DESKTOP"), "HISUDA_HOST_DESKTOP_LAB=" + os.Getenv("HISUDA_TEST_DESKTOP_LAB"), "HISUDA_HOST_CERT=" + nc, "HISUDA_HOST_KEY=" + nk, "HISUDA_HOST_SERVER_CA=" + ca, "HISUDA_HOST_BOX_DIR=" + state}
		for key, src := range map[string]string{"CUBE_CA": "CA", "BOX_MANAGEMENT": "MGMT_GATEWAY", "BOX_DATA": "DATA_GATEWAY", "BOX_TEMPLATE": "TEMPLATE", "BOX_KEY": "KEY_FILE", "BOX_INIT": "INIT_FILE"} {
			cmd.Env = append(cmd.Env, "HISUDA_HOST_"+key+"="+os.Getenv("HISUDA_TEST_CUBE_"+src))
		}
		stdout, err := cmd.StdoutPipe()
		check(t, err)
		cmd.Stderr = os.Stderr
		check(t, cmd.Start())
		stopHost = func() {
			if cmd.ProcessState == nil {
				if err := cmd.Process.Signal(syscall.SIGTERM); err != nil {
					t.Error("host stop")
				}
				if err := cmd.Wait(); err != nil {
					t.Error("host shutdown")
				}
			}
		}
		t.Cleanup(stopHost)
		line, err := bufio.NewReader(stdout).ReadString('\n')
		check(t, err)
		fields := strings.Fields(line)
		if len(fields) != 4 || fields[0] != "host" || fields[3] != "headless" {
			t.Fatal("invalid node")
		}
		t.Log("Host PID", cmd.Process.Pid, "mode", fields[3])
		l.args = []string{"HISUDA_API_PASSWORD=" + os.Getenv("HISUDA_API_PASSWORD"), "HISUDA_FILE_VOLUME=" + l.volume, "HISUDA_BOX_ENDPOINT=" + fields[1], "HISUDA_BOX_BOOT=" + fields[2], "HISUDA_PROBE_CERT=" + cp, "HISUDA_PROBE_KEY=" + kp, "HISUDA_PROBE_HOST_CA=" + ca}
	}
	l.restartHost()
	l.serve(t, "headless")
	return l
}
func actionBody(bot string, a host.BoxAction) string {
	b, _ := json.Marshal(struct {
		V   int    `json:"version"`
		Bot string `json:"bot_id"`
		host.BoxAction
	}{1, bot, a})
	return string(b)
}
func (l *boxLab) bind(a host.BoxAction) host.BoxAction {
	if a.Action != "open" && a.Box == "" {
		a.Box, a.Generation = l.box, l.gen
	}
	return a
}
func (l *boxLab) submit(t *testing.T, k string, a host.BoxAction) string {
	t.Helper()
	var s boxStatus
	read(t, l.c.call(t, "/api/boxes", k, actionBody(l.bot, l.bind(a)), 202), &s)
	if s.Effect == "" {
		t.Fatal("no effect")
	}
	return s.Effect
}
func (l *boxLab) await(t *testing.T, id string) boxStatus {
	t.Helper()
	for end := time.Now().Add(28 * time.Second); time.Now().Before(end); time.Sleep(60 * time.Millisecond) {
		var s boxStatus
		read(t, l.c.call(t, "/api/boxes/"+id, "", "", 200), &s)
		if s.Effect != id {
			t.Fatal("wrong effect")
		}
		switch s.State {
		// 原租约过期后先标 unknown，待同一 Effect 的只读核对提交。
		case "prepared", "dispatching", "unknown":
			continue
		default:
			return s
		}
	}
	t.Fatal("missing box result")
	return boxStatus{}
}
func (l *boxLab) perform(t *testing.T, a host.BoxAction) boxReceipt {
	t.Helper()
	s := l.await(t, l.submit(t, random(), a))
	if s.State != "succeeded" || s.Result.Box == "" || s.Result.Generation < 1 {
		t.Fatalf("action %s state %s reason %s", a.Action, s.State, s.Result.Reason)
	}
	if a.Action == "open" {
		l.box, l.gen = s.Result.Box, s.Result.Generation
	}
	if l.box != s.Result.Box || l.gen != s.Result.Generation {
		t.Fatal("box generation changed")
	}
	return s.Result
}
func openAction() host.BoxAction { return host.BoxAction{Action: "open", CPU: 1000, Memory: 1024} }
func (l *boxLab) destroy(t *testing.T) {
	t.Helper()
	if l.box == "" {
		return
	}
	if fixture(t, "select count(*) from app.boxes where id='"+l.box+"' and active_effect is not null") != "0" {
		t.Error("pending reconciliation, destroy withheld")
		return
	}
	if l.perform(t, host.BoxAction{Action: "destroy"}).Observed != "destroyed" {
		t.Fatal("not destroyed")
	}
	if fixture(t, "select count(*) from app.resource_reservations where resource_ref='"+l.box+"' and state<>'released'") != "0" {
		t.Fatal("holds not released")
	}
	l.box = ""
}

// 只在实名用例启动的子进程中执行，合成会话经匿名管道传入，不写文件。
func TestBoxProcess(t *testing.T) {
	if os.Getenv("HISUDA_BOX_CLIENT") != "1" {
		t.Skip("invoked by T1602")
	}
	var input struct{ Cert, Cookie, Bot, Key string }
	check(t, json.NewDecoder(os.Stdin).Decode(&input))
	ca := x509.NewCertPool()
	if !ca.AppendCertsFromPEM([]byte(input.Cert)) {
		t.Fatal("no trust")
	}
	c := http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: ca, MinVersion: tls.VersionTLS13}}, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	const endpoint = "https://localhost:8000"
	req, err := http.NewRequest("POST", endpoint+"/api/boxes", strings.NewReader(actionBody(input.Bot, openAction())))
	check(t, err)
	req.Header.Set("Origin", endpoint)
	req.Header.Set("Cookie", input.Cookie)
	req.Header.Set("Idempotency-Key", input.Key)
	req.Header.Set("Content-Type", "application/json")
	r, err := c.Do(req)
	check(t, err)
	defer r.Body.Close()
	var s boxStatus
	if r.StatusCode == 202 {
		check(t, json.NewDecoder(r.Body).Decode(&s))
	}
	fmt.Printf("%d %s\n", r.StatusCode, s.Effect)
}

func TestT1602(t *testing.T) {
	l := realBox(t, false)
	t.Run("unit_and_mount_validation", func(t *testing.T) {
		l.c.expect(t, "/api/boxes", random(), actionBody(l.bot, host.BoxAction{Action: "open", CPU: 1000, Memory: 100}), 422)
		checkMountPolicy(t)
	})
	t.Run("r17_concurrent_first_boot_and_lifecycle", func(t *testing.T) {
		type claim struct {
			status int
			effect string
			err    error
		}
		start := make(chan struct{})
		outs := [2]claim{}
		keys := []string{random(), random()}
		bots := []string{l.bot, l.other}
		// 两个独立 HTTPS 客户端用匿名管道接收本次合成登录。参数和环境无会话。
		url, err := url.Parse(l.c.url)
		check(t, err)
		var session string
		for _, ck := range l.c.Jar.Cookies(url) {
			if ck.Name == "__Host-hisuda" {
				session = ck.String()
			}
		}
		if session == "" {
			t.Fatal("missing session")
		}
		fixture(t, "alter table app.boxes add constraint test_lost_receipt check (observed_state<>'running') not valid")
		var wg sync.WaitGroup
		for i, bot := range bots {
			bin, e := os.Executable()
			check(t, e)
			pemCA, e := os.ReadFile(l.cert)
			check(t, e)
			cmd := exec.CommandContext(t.Context(), bin, "-test.run=^TestBoxProcess$")
			cmd.Env = []string{"HISUDA_BOX_CLIENT=1"}
			var buf bytes.Buffer
			cmd.Stdout = &buf
			in, err := cmd.StdinPipe()
			check(t, err)
			check(t, cmd.Start())
			t.Log("client PID", cmd.Process.Pid)
			wg.Go(func() {
				<-start
				e := json.NewEncoder(in).Encode(map[string]string{"Cert": string(pemCA), "Cookie": session, "Bot": bot, "Key": keys[i]})
				outs[i].err = errors.Join(e, in.Close(), cmd.Wait())
				values := strings.Fields(buf.String())
				if len(values) >= 2 {
					outs[i].status, _ = strconv.Atoi(values[0])
					outs[i].effect = values[1]
				}
			})
		}
		close(start)
		wg.Wait()
		for _, o := range outs {
			check(t, o.err)
			if o.status != 202 && o.status != 409 {
				t.Fatal("invalid status", o.status)
			}
		}
		// 只破坏专库的首次写回。Host 已完成真实创建，待旧租约届满才从原回执补证。
		for end := time.Now().Add(10 * time.Second); ; time.Sleep(40 * time.Millisecond) {
			files, e := filepath.Glob(filepath.Join(l.state, "*.receipt"))
			check(t, e)
			if len(files) == 1 {
				break
			}
			if time.Now().After(end) {
				t.Fatal("missing durable receipt")
			}
		}
		pending := fixture(t, "select active_effect from app.boxes where observed_state='creating'")
		if len(pending) != 36 {
			t.Fatal("lost receipt not observed")
		}
		l.c.expect(t, "/api/boxes", random(), actionBody(l.bot, openAction()), 409)
		l.stop()
		l.restartHost()
		fixture(t, "alter table app.boxes drop constraint test_lost_receipt")
		l.serve(t, "headless")
		t.Log("creating fenced, restarted Host and Server, query only")
		winner := -1
		for i, v := range outs {
			check(t, v.err)
			if v.status == 409 {
				continue
			}
			if v.status != 202 || v.effect == "" {
				t.Fatalf("open status %d", v.status)
			}
			s := l.await(t, v.effect)
			if s.State == "cancelled" && s.Result.Reason == "box_busy_or_stale" {
				continue
			}
			if s.State != "succeeded" {
				t.Fatalf("open %s %s", s.State, s.Result.Reason)
			}
			if l.box != "" && (l.box != s.Result.Box || l.gen != s.Result.Generation) {
				t.Fatal("two boxes")
			}
			l.box, l.gen = s.Result.Box, s.Result.Generation
			if s.Result.Created {
				if winner != -1 {
					t.Fatal("two creators")
				}
				winner = i
			}
		}
		if winner < 0 || l.box == "" || l.gen != 1 {
			t.Fatal("no first boot")
		}
		defer l.destroy(t)
		l.bot = bots[winner]
		if l.submit(t, keys[winner], openAction()) != outs[winner].effect {
			t.Fatal("replay changed effect")
		}
		if fixture(t, "select count(*) from run.effects where action='box' and state='succeeded' and receipt @> '{\"created\":true,\"cost_micro\":0}' and receipt->>'box_id'='"+l.box+"'") != "1" {
			t.Fatal("creation cost evidence")
		}
		if fixture(t, "select count(*) from app.resource_reservations where resource_ref='"+l.box+"' and state='active'") != "3" {
			t.Fatal("reservation count")
		}
		if l.perform(t, host.BoxAction{Action: "connect"}).Observed != "running" {
			t.Fatal("not running")
		}
		p := l.perform(t, host.BoxAction{Action: "probe"}).Probe
		if p == nil || p.UID != 1000 || p.GID != 1000 {
			t.Fatal("guest privilege")
		}
		for _, h := range p.HeaderNames {
			if h == "x-api-key" || h == "authorization" || h == "x-hisuda-init" {
				t.Fatal("credential header forwarded")
			}
		}
		t.Log("two Bots", outs[0].status, outs[1].status, "one creation, three holds, guest 1000:1000")
		l.serve(t, "drain")
		l.c.expect(t, "/api/boxes", random(), actionBody(l.bot, openAction()), 503)
	})
}

// 这是已确认存在的前序数据形态，旧业务接口不能继续绕开 product。
func TestBoxFences(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	pool := openBoxTestPool(t)
	defer pool.Close()
	var direct bool
	check(t, pool.QueryRow(t.Context(), `SELECT coalesce(has_function_privilege(current_user,to_regprocedure('app.claim_personal_box(uuid,uuid,uuid,integer,integer,integer)'),'EXECUTE'),false) OR coalesce(has_function_privilege(current_user,to_regprocedure('app.update_box_state(uuid,bigint,text,text,text,uuid)'),'EXECUTE'),false)`).Scan(&direct))
	if direct {
		t.Error("legacy claim or update still callable without product effect")
	}
	if got := fixture(t, `BEGIN;
 DO $$
 DECLARE u uuid; t uuid;
 BEGIN
 INSERT INTO app.users(realm,display_name,locale,timezone,state) VALUES('customer','local-fixture','en','UTC','active') RETURNING id INTO u;
 INSERT INTO app.tenants(kind,owner_user_id,name,state) VALUES('personal',u,'local','active') RETURNING id INTO t;
 INSERT INTO app.tenant_members(tenant_id,user_id,role,state) VALUES(t,u,'owner','active');
 INSERT INTO app.boxes(tenant_id,owner_user_id,owner_account_id,scope_kind,box_kind,desired_state,observed_state)
 VALUES(t,u,u,'personal','computer','destroyed','unknown');
 BEGIN
 INSERT INTO app.boxes(tenant_id,owner_user_id,owner_account_id,scope_kind,box_kind,desired_state,observed_state,profile)
 VALUES(t,u,u,'personal','computer','running','creating','gui');
 EXCEPTION WHEN unique_violation THEN RETURN;
 END;
 PERFORM set_config('hisuda.second_claim','allowed',true);
 END $$;
 SELECT coalesce(current_setting('hisuda.second_claim',true),'fenced');
 ROLLBACK;`); got != "fenced" {
		t.Error("second claim while destruction unknown", got)
	}
}

// 仅模拟供应商回执丢失。登录、授权、领取、预留及隔离均使用专库。
func boxGrant(t *testing.T, bot string, bots ...string) {
	allowed, _ := json.Marshal(append([]string{bot}, bots...))
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['box.control','box.work','box.files'],constraints=constraints||'{"box_cost":0,"box_profile":"headless","box_bots":%s}',revision=revision+1 where tenant_id=(select tenant_id from app.bots where id='%s')`, allowed, bot))
}
func TestBoxLedger(t *testing.T) {
	c := customer(t)
	c.register(t, random()[:18]+"@example.invalid", random())
	bot := c.create(t, random()).Bot.ID
	pool := openBoxTestPool(t)
	defer pool.Close()
	ctx := t.Context()
	u, err := url.Parse(c.url)
	check(t, err)
	var tok []byte
	for _, cookie := range c.Jar.Cookies(u) {
		if cookie.Name == "__Host-hisuda" {
			hash := sha256.Sum256([]byte(cookie.Value))
			tok = hash[:]
		}
	}
	open := `{"action":"open","cpu_millicores":1000,"memory_mib":1024}`
	submit := func(key, req string) (id string, err error) {
		err = pool.QueryRow(ctx, "select app.box_submit($1,$2,$3,$4,8)::text", tok, bot, key, req).Scan(&id)
		return
	}
	if _, e := submit(random(), open); e == nil {
		t.Fatal("ungranted open")
	}
	boxGrant(t, bot)
	key := random()
	id, e := submit(key, open)
	check(t, e)
	again, e := submit(key, open)
	check(t, e)
	if id != again {
		t.Fatal("duplicate intent")
	}
	const worker = "01a27f36-4208-7123-9a5a-74c804a9e1c1"
	start := func(id string) string {
		var ev string
		var gen int64
		check(t, pool.QueryRow(ctx, `select event_id::text,generation from run.pick(null,$1,'{"Capacity":4,"Active":10,"Min":1,"Max":2,"Borrow":false,"Aging":20}')`, worker).Scan(&ev, &gen))
		var v struct {
			Resource, Effect string
			Generation       int64
		}
		check(t, pool.QueryRow(ctx, "select app.start_box($1,$2,$3,true)", ev, worker, gen).Scan(&v))
		if v.Resource == "" || v.Effect != id || v.Generation != 1 {
			t.Fatal("missing dispatch", v)
		}
		return v.Resource
	}
	box := start(id)
	finish := func(id string, who any, outcome string) bool {
		var ok bool
		check(t, pool.QueryRow(ctx, `select app.finish_box($1,$2,1,$3,1,'fixture-local',$4,'{}')`, id, who, box, outcome).Scan(&ok))
		return ok
	}
	holds := func(state string) string {
		return fixture(t, "select count(*) from app.resource_reservations where resource_ref='"+box+"' and state='"+state+"'")
	}
	if !finish(id, worker, "unknown") || holds("unknown") != "3" {
		t.Fatal("lost create released capacity")
	}
	if _, e = submit(random(), open); e == nil {
		t.Fatal("second create while unknown")
	}
	if finish(id, worker, "succeeded") || !finish(id, nil, "succeeded") || holds("active") != "3" {
		t.Fatal("query or stale worker")
	}
	destroy := fmt.Sprintf(`{"action":"destroy","box_id":"%s","generation":1}`, box)
	did, e := submit(random(), destroy)
	check(t, e)
	if start(did) != box || !finish(did, worker, "unknown") || holds("unknown") != "3" {
		t.Fatal("destroy unknown")
	}
	if _, e = submit(random(), open); e == nil {
		t.Fatal("second claim on lost destroy")
	}
	if !finish(did, nil, "succeeded") || holds("released") != "3" {
		t.Fatal("unreleased capacity")
	}
	if _, e = submit(random(), destroy); e == nil {
		t.Fatal("stale generation")
	}
	if fixture(t, "select generation,observed_state from app.boxes where id='"+box+"'") != "2|destroyed" {
		t.Fatal("wrong generation")
	}
}
