package host

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ed25519"
	"crypto/hkdf"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/netip"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

const BoxOperations = "/internal/host/box"
const MaxBoxFile = 1 << 20

var sandboxID = regexp.MustCompile("^[A-Za-z0-9_-]{1,128}$")

// 仅允许受控开发无头规格。外部请求不能指定供应商、内网地址或挂载源。
type BoxAction struct {
	Action        string `json:"action"`
	Box           string `json:"box_id,omitempty"`
	Generation    int64  `json:"generation,omitempty"`
	CPU           int    `json:"cpu_millicores,omitempty"`
	Memory        int    `json:"memory_mib,omitempty"`
	Command       string `json:"command,omitempty"`
	Handle        string `json:"handle_id,omitempty"`
	Cursor        int64  `json:"cursor,omitempty"`
	Rows          uint16 `json:"rows,omitempty"`
	Cols          uint16 `json:"cols,omitempty"`
	Input         string `json:"input,omitempty"`
	CancelAfterMS int    `json:"cancel_after_ms,omitempty"`
	Path          string `json:"path,omitempty"`
	Version       string `json:"version_id,omitempty"`
	SHA           string `json:"sha256,omitempty"`
	Task          string `json:"task_id,omitempty"`
	Locale        string `json:"locale,omitempty"`
}

func (a BoxAction) Script() bool { return a.Action == "skill_run" || a.Action == "skill_trial" }

var skillPin = regexp.MustCompile("^[0-9a-f-]{36}@[1-9][0-9]{0,2}@[1-9][0-9]{0,17}$")

func (a BoxAction) Valid() bool {
	basic := BoxAction{Action: a.Action, Box: a.Box, Generation: a.Generation}
	if a.Action == "open" {
		return a == (BoxAction{Action: "open", CPU: 1000, Memory: 1024})
	}
	if !identifier.MatchString(a.Box) || a.Generation < 1 {
		return false
	}
	switch a.Action {
	case "desktop":
		// 只将支持的界面语言写入桌面启动请求，其他动作不得携带。
		switch a.Locale {
		case "", "zh-CN", "zh-TW", "en":
			basic.Locale = a.Locale
		default:
			return false
		}
	case "connect", "destroy", "probe", "pause", "resume", "snapshot", "restart", "reset", "force_restart":
	case "hold":
		if !identifier.MatchString(a.Task) {
			return false
		}
		basic.Task = a.Task
	case "restore", "clone", "fork":
		h, e := hex.DecodeString(a.SHA)
		if e != nil || len(h) != 32 || !identifier.MatchString(a.Version) {
			return false
		}
		basic.Version, basic.SHA = a.Version, a.SHA
	case "stdio":
		// 仅为隔离示例开放一个固定取消窗口，不用自然语言内容触发取消。
		if a.CancelAfterMS != 0 && a.CancelAfterMS != 600 {
			return false
		}
		basic.CancelAfterMS = a.CancelAfterMS
		if !stdioInput.MatchString(a.Input) {
			return false
		}
		basic.Input = a.Input
	case "skill_run", "skill_trial":
		h, e := hex.DecodeString(a.SHA)
		if e != nil || len(h) != 32 || !skillPin.MatchString(a.Path) || a.Version != "" && !identifier.MatchString(a.Version) {
			return false
		}
		basic.Path, basic.Version, basic.SHA = a.Path, a.Version, a.SHA
	case "shell":
		if strings.TrimSpace(a.Command) == "" || len(a.Command) > 8192 || strings.ContainsRune(a.Command, 0) {
			return false
		}
		basic.Command = a.Command
	case "poll", "kill", "input", "resize", "pty":
		if a.Action != "pty" {
			b, e := hex.DecodeString(a.Handle)
			if e != nil || len(b) != 16 {
				return false
			}
			basic.Handle = a.Handle
		}
		switch a.Action {
		case "poll":
			if a.Cursor < 0 {
				return false
			}
			basic.Cursor = a.Cursor
		case "input":
			if len(a.Input) == 0 || len(a.Input) > 4096 {
				return false
			}
			basic.Input = a.Input
		case "pty", "resize":
			if a.Rows == 0 || a.Cols == 0 || a.Rows > 500 || a.Cols > 500 {
				return false
			}
			basic.Rows = a.Rows
			basic.Cols = a.Cols
		}
	case "mount", "save":
		if len(a.Path) > 255 || !filepath.IsLocal(a.Path) || path.Clean(a.Path) != a.Path || a.Path == "." || strings.ContainsAny(a.Path, "\\\x00") || a.Task != "" && !identifier.MatchString(a.Task) {
			return false
		}
		basic.Path = a.Path
		basic.Task = a.Task
		if a.Action == "mount" {
			b, e := hex.DecodeString(a.SHA)
			if e != nil || len(b) != 32 || !identifier.MatchString(a.Version) {
				return false
			}
			basic.Version = a.Version
			basic.SHA = a.SHA
		}
	default:
		return false
	}
	return basic == a
}

type BoxBody struct {
	Desktop  *Desktop    `json:",omitempty"`
	Refs     []BoxAction `json:",omitempty"`
	Action   BoxAction
	Provider string
	Query    bool
	Bytes    []byte `json:",omitempty"`
}

func (b BoxBody) Hash() string {
	raw, _ := json.Marshal(b)
	return fmt.Sprintf("%x", sha256.Sum256(append([]byte("hisuda/box/v1/"+CubeCommit), raw...)))
}

type BoxRequest struct {
	Request
	Body BoxBody
}
type BoxResult struct {
	BeforeBoot string            `json:"before_boot,omitempty"`
	AfterBoot  string            `json:"after_boot,omitempty"`
	Process    *GuestProcessInfo `json:"process,omitempty"`
	Probe      *GuestProbeResult `json:"probe,omitempty"`
	SHA        string            `json:"sha256,omitempty"`
	Version    string            `json:"version_id,omitempty"`
	Class      string            `json:"classification,omitempty"`
	Reason     string            `json:"reason,omitempty"`
}
type BoxResponse struct {
	Effect, Operation, Provider, Outcome string
	Result                               BoxResult
	Data                                 []byte `json:",omitempty"`
}
type boxService struct {
	client *BoxClient
	dir    *os.Root
	seal   cipher.AEAD
}

func openBoxService(roots *x509.CertPool) (*boxService, error) {
	dir := os.Getenv("HISUDA_HOST_BOX_DIR")
	if dir == "" {
		return nil, nil
	}
	info, err := os.Lstat(dir)
	if err != nil || !info.IsDir() || !filepath.IsAbs(dir) || info.Mode().Perm()&0077 != 0 {
		return nil, errors.New("invalid_box_state_dir")
	}
	mgmt, err := netip.ParseAddrPort(os.Getenv("HISUDA_HOST_BOX_MANAGEMENT"))
	if err != nil {
		return nil, errors.New("invalid_management")
	}
	data, err := netip.ParseAddrPort(os.Getenv("HISUDA_HOST_BOX_DATA"))
	if err != nil {
		return nil, errors.New("invalid_data")
	}
	keyfile := os.Getenv("HISUDA_HOST_BOX_KEY")
	st, err := os.Lstat(keyfile)
	if err != nil || !st.Mode().IsRegular() || st.Mode().Perm()&0077 != 0 || st.Size() > 4096 {
		return nil, errors.New("invalid_host_key_file")
	}
	secret, err := os.ReadFile(keyfile)
	if err != nil {
		return nil, errors.New("missing_management_identity")
	}
	client, err := NewBoxClient(mgmt, data, roots, string(secret), os.Getenv("HISUDA_HOST_BOX_TEMPLATE"))
	clear(secret)
	if err != nil {
		return nil, err
	}
	initFile := os.Getenv("HISUDA_HOST_BOX_INIT")
	initStat, e := os.Lstat(initFile)
	if e != nil || !initStat.Mode().IsRegular() || initStat.Mode().Perm()&0077 != 0 || initStat.Size() > 4096 {
		return nil, errors.New("invalid_guest_bootstrap")
	}
	initKey, e := os.ReadFile(initFile)
	if e != nil || len(initKey) < 32 || strings.TrimSpace(string(initKey)) == client.MgmtKey {
		return nil, errors.New("invalid_guest_bootstrap")
	}
	client.initKey = strings.TrimSpace(string(initKey))
	clear(initKey)
	// 每个会话独立加密 Host 日志，文件名作为关联数据绑定租户、代次和操作。
	key, err := hkdf.Key(sha256.New, []byte(client.initKey), nil, "hisuda/host/box-journal/v1", 32)
	if err != nil {
		return nil, err
	}
	block, err := aes.NewCipher(key)
	clear(key)
	if err != nil {
		return nil, err
	}
	seal, err := cipher.NewGCMWithRandomNonce(block)
	if err != nil {
		return nil, err
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		return nil, errors.New("invalid_box_state_dir")
	}
	return &boxService{client, root, seal}, nil
}

// 先独占写入派发证明再调用 Cube。没有完整结果只能查证，禁止重发。
func (s *boxService) put(name string, v any) error {
	f, e := s.dir.OpenFile(name, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if e != nil {
		return e
	}
	raw, e := json.Marshal(v)
	if e == nil {
		_, e = f.Write(s.seal.Seal(nil, nil, raw, []byte(name)))
	}
	clear(raw)
	if e == nil {
		e = f.Sync()
	}
	if e = errors.Join(e, f.Close()); e != nil {
		return e
	}
	d, e := s.dir.Open(".")
	if e != nil {
		return e
	}
	return errors.Join(d.Sync(), d.Close())
}
func (s *boxService) get(name string, out any) error {
	f, e := s.dir.Open(name)
	if e != nil {
		return e
	}
	defer f.Close()
	buf, e := io.ReadAll(io.LimitReader(f, 8<<20))
	if e != nil {
		return e
	}
	raw, e := s.seal.Open(nil, nil, buf, []byte(name))
	if e != nil {
		return e
	}
	defer clear(raw)
	return json.Unmarshal(raw, out)
}

func (n *node) boxCall(w http.ResponseWriter, r *http.Request, key ed25519.PublicKey) {
	s := n.boxes
	if s == nil {
		w.WriteHeader(403)
		return
	}
	raw, e := io.ReadAll(http.MaxBytesReader(w, r.Body, 2<<20))
	var req BoxRequest
	if e != nil || json.Unmarshal(raw, &req) != nil {
		w.WriteHeader(400)
		return
	}
	canonical, _ := json.Marshal(req)
	p, b := req.Permit, req.Body
	now := time.Now().Unix()
	if !bytes.Equal(canonical, raw) || !p.ValidTarget() || p.Boot != n.boot || p.Tenant != n.Tenant || p.Policy != n.Policy ||
		p.Dispatch != n.Dispatch || p.Issued > now || p.Issued < now-30 || p.Expires <= now || p.Expires-p.Issued > 30 ||
		!b.Action.Valid() || p.BodyHash != b.Hash() || !ed25519.Verify(key, p.Message(), req.Signature) ||
		b.Action.Action != "open" && (b.Action.Box != p.Resource || b.Action.Generation != p.Generation) ||
		b.Provider != "" && !sandboxID.MatchString(b.Provider) {
		w.WriteHeader(403)
		return
	}
	id := fmt.Sprintf("%s.%s.%d", p.Tenant, p.Resource, p.Generation)
	op := id + "." + p.Effect + "." + p.Operation
	var res BoxResponse
	ctx, cancel := context.WithDeadline(r.Context(), time.Unix(p.Expires, 0))
	defer cancel()
	if b.Desktop != nil {
		if b.Action.Action != "desktop" || b.Query || len(b.Bytes) > 0 {
			w.WriteHeader(403)
			return
		}
		s.desktopCall(ctx, w, id, b, p)
		return
	}
	if b.Action.Action == "desktop" {
		_ = http.NewResponseController(w).SetWriteDeadline(time.Unix(p.Expires, 0))
	}
	if b.Query {
		res, e = s.reconcile(ctx, id, op, p, b)
		if e != nil {
			w.WriteHeader(404)
			return
		}
	} else {
		if b.Action.Action == "mount" && (len(b.Bytes) == 0 || len(b.Bytes) > MaxBoxFile || fmt.Sprintf("%x", sha256.Sum256(b.Bytes)) != b.Action.SHA) ||
			b.Action.Script() && (len(b.Bytes) < 1 || len(b.Bytes) > 3072) || !b.Action.Script() && b.Action.Action != "mount" && len(b.Bytes) > 0 {
			w.WriteHeader(400)
			return
		}
		if s.put("effect."+p.Effect, boxIntent{p, b.Action, b.Provider}) != nil || s.put("operation."+p.Operation, p) != nil {
			w.WriteHeader(409)
			return
		}
		res = BoxResponse{Effect: p.Effect, Operation: p.Operation, Provider: b.Provider, Outcome: "succeeded"}
		if b.Action.Action == "stdio" {
			s.relay(w, ctx, id, op, p, b, res)
			return
		}
		if err := s.execute(ctx, id, p, b, &res); err != nil {
			// 未观察到成功回执时禁止用网络错误推断未执行。
			var rejected guestRejected
			if b.Action.Action == "desktop" && res.Result.Reason != "" {
				res.Outcome = "failed"
			} else if !errors.As(err, &rejected) || b.Action.Action == "open" || b.Action.Action == "destroy" {
				w.WriteHeader(502)
				return
			}
			res.Outcome = "failed"
			if res.Result.Reason == "" {
				res.Result.Reason = "guest_rejected"
			}
		}
		if s.put(op+".receipt", res) != nil {
			w.WriteHeader(502)
			return
		}
	}
	w.Header().Set("Content-Type", "application/json")
	if json.NewEncoder(w).Encode(res) != nil {
		return
	}
}

// 重查只读取原票据、清单和已有实例。缺少绑定时不能用查询权发起初始化或替换。
func (s *boxService) reconcile(ctx context.Context, id, op string, p Permit, b BoxBody) (BoxResponse, error) {
	var prior boxIntent
	var res BoxResponse
	if err := s.get("effect."+p.Effect, &prior); err != nil || prior.Scope != p.Scope || prior.Operation != p.Operation || prior.Action != b.Action || prior.Provider != b.Provider {
		return res, errors.New("unconfirmed_intent")
	}
	err := s.get(op+".receipt", &res)
	if err == nil && (res.Effect != p.Effect || res.Operation != p.Operation) {
		return BoxResponse{}, errors.New("receipt_mismatch")
	}
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return BoxResponse{}, err
	}
	if b.Action.Action == "open" && b.Provider == "" {
		provider, e := s.client.findCreation(ctx, p.Operation)
		if e != nil || err == nil && provider != res.Provider {
			return BoxResponse{}, errors.New("creation_unconfirmed")
		}
		if err != nil {
			// 仅在已保存绑定且可认证的前提下核现状。
			b.Provider = provider
			res = BoxResponse{Effect: p.Effect, Operation: p.Operation, Provider: provider, Outcome: "succeeded"}
			if e := s.execute(ctx, id, p, b, &res); e != nil {
				return BoxResponse{}, e
			}
			return res, s.put(op+".receipt", res)
		}
	}
	if err != nil && b.Action.Replace() {
		// 仅用已落盘的新代健康证明和旧代隔离事实补丢失的响应，不重发创建。
		var proof BoxResponse
		if s.get("verified."+p.Effect, &proof) != nil || proof.Operation != p.Operation || proof.Effect != p.Effect || proof.Provider == b.Provider || proof.Result.BeforeBoot == proof.Result.AfterBoot {
			return res, err
		}
		if state, e := s.client.GetSandboxStatus(ctx, b.Provider); e != nil || state != "destroyed" {
			return res, err
		}
		if state, e := s.client.GetSandboxStatus(ctx, proof.Provider); e != nil || state != "running" {
			return res, err
		}
		return proof, s.put(op+".receipt", proof)
	}
	if err != nil && (b.Action.Action == "pause" || b.Action.Action == "resume") {
		var inst BoxInstance
		if e := s.get(id+".binding", &inst); e != nil || inst.SandboxID != b.Provider {
			return res, err
		}
		res = BoxResponse{Effect: p.Effect, Operation: p.Operation, Provider: b.Provider, Outcome: "succeeded"}
		if e := s.observePower(ctx, &inst, b.Action, &res); e != nil {
			return BoxResponse{}, e
		}
		return res, s.put(op+".receipt", res)
	}
	if err != nil && b.Action.Action == "destroy" {
		var retired Permit
		if e := s.get(id+".retired", &retired); e != nil || retired.Effect != p.Effect || retired.Operation != p.Operation {
			return BoxResponse{}, err
		}
		state, e := s.client.GetSandboxStatus(ctx, b.Provider)
		if e == nil && state == "destroyed" {
			res = BoxResponse{Effect: p.Effect, Operation: p.Operation, Provider: b.Provider, Outcome: "succeeded"}
			return res, s.put(op+".receipt", res)
		}
	}
	return res, err
}

type boxIntent struct {
	Permit
	Action   BoxAction
	Provider string
}

func (s *boxService) execute(ctx context.Context, id string, p Permit, b BoxBody, res *BoxResponse) error {
	c, a := s.client, b.Action
	var inst BoxInstance
	if a.Action == "open" && b.Provider == "" {
		// 唯一代次只尝试创建一次，即使 Host 重启也不重派。
		if e := s.put(id+".create", p); e != nil {
			return e
		}
		created, e := c.createBox(ctx, p.Operation, a.CPU, a.Memory, func(inst *BoxInstance) error { return s.put(id+".binding", inst) })
		if e != nil {
			return e
		}
		inst = *created
		res.Provider = inst.SandboxID
	} else {
		if e := s.get(id+".binding", &inst); e != nil || inst.SandboxID != b.Provider || inst.BoxToken == "" {
			return errors.New("unbound_box")
		}
		if _, e := s.dir.Lstat(id + ".retired"); !errors.Is(e, os.ErrNotExist) {
			return errors.New("retired_box")
		}
		if a.Action == "destroy" {
			if e := s.put(id+".retired", p); e != nil {
				return e
			}
			if e := c.DestroyBox(ctx, b.Provider); e != nil {
				return e
			}
			state, e := c.GetSandboxStatus(ctx, b.Provider)
			if e != nil || state != "destroyed" {
				return errors.New("destroy_unconfirmed")
			}
			desktops.Delete(id)
			desktops.Delete(id + ".view")
			return nil
		}
		if a.Checkpoint() || a.Replace() {
			return s.swap(ctx, id, p, b, &inst, res)
		}
		if a.Action == "pause" || a.Action == "resume" {
			return s.maintain(ctx, &inst, a, res)
		}
		state, e := c.GetSandboxStatus(ctx, b.Provider)
		if e != nil || state != "running" {
			return errors.New("box_unconfirmed")
		}
		ip, e := c.LookupSandboxIP(ctx, b.Provider)
		if e != nil {
			return e
		}
		// 暂停后地址可能变更，按已绑定 provider 重查并继续使用该 Guest 的独立认证。
		inst.SandboxIP = ip
	}
	var proc GuestProcessInfo
	var err error
	switch a.Action {
	case "desktop":
		return s.bootDesktop(ctx, id, p, &inst, res, a.Locale)
	case "open", "connect", "probe", "hold":
		probe, e := c.ProbeGuest(ctx, &inst, a.Action == "probe")
		if e != nil {
			return e
		}
		if probe.UID != 1000 || probe.GID != 1000 {
			return errors.New("guest_identity")
		}
		for _, name := range probe.HeaderNames {
			if strings.EqualFold(name, "x-api-key") || strings.EqualFold(name, "authorization") {
				return errors.New("guest_headers")
			}
		}
		res.Result.Probe = &probe
		return nil
	case "mount":
		wr, e := c.WriteFile(ctx, &inst, a.Path, b.Bytes, true)
		if e != nil {
			return e
		}
		if wr.SHA256 != a.SHA || wr.Size != int64(len(b.Bytes)) {
			return errors.New("guest_file_digest")
		}
		res.Result.SHA = wr.SHA256
		res.Result.Version = a.Version
		return nil
	case "save":
		res.Data, res.Result.SHA, err = c.ReadFile(ctx, &inst, a.Path)
		if err != nil {
			return err
		}
		if len(res.Data) == 0 || len(res.Data) > MaxBoxFile {
			return guestRejected(413)
		}
		return nil
	case "skill_run", "skill_trial":
		// 十六进制隔开 Shell 与脚本，忽略用户站点和当前目录，不写脚本文件。
		cmd := `exec /usr/local/bin/python3 -I -S -B -c 'exec(bytes.fromhex("` + hex.EncodeToString(b.Bytes) + `"))'`
		proc, err = c.StartProcess(ctx, &inst, GuestProcessStart{OperationKey: p.Operation, Cmd: cmd, TimeoutMS: 10000})
		res.Result.SHA, res.Result.Version = a.SHA, a.Version
	case "shell":
		proc, err = c.StartProcess(ctx, &inst, GuestProcessStart{OperationKey: p.Operation, Cmd: a.Command, TimeoutMS: 300000})
	case "pty":
		proc, err = c.StartPTY(ctx, &inst, GuestPTYStart{OperationKey: p.Operation, Rows: a.Rows, Cols: a.Cols})
	case "poll":
		proc, err = c.PollProcess(ctx, &inst, a.Handle, a.Cursor, 300)
	case "kill":
		proc, err = c.KillProcess(ctx, &inst, a.Handle)
	case "input":
		return c.SendPTYInput(ctx, &inst, a.Handle, []byte(a.Input))
	case "resize":
		return c.ResizePTY(ctx, &inst, a.Handle, a.Rows, a.Cols)
	default:
		return errors.New("unknown_action")
	}
	if err != nil {
		return err
	}
	if proc.HandleID == "" || a.Handle != "" && proc.HandleID != a.Handle {
		return errors.New("missing_handle")
	}
	if _, err = base64.StdEncoding.DecodeString(proc.DataB64); err != nil {
		return errors.New("invalid_output")
	}
	res.Result.Process = &proc
	return nil
}

var stdioInput = regexp.MustCompile("^[a-z]{1,32}$")

// 受审的独立示例进程，固定标准库，真实处理请求、目录和通知。只在 Guest 内启动。
const stdioExample = `import os,sys,json,signal
signal.alarm(18)
assert os.getuid()==1000
assert not os.path.exists("/mnt/c") and not os.path.exists("/run/hs210-review")
assert not any(k.startswith("HISUDA_") for k in os.environ)
print("diagnostic",file=sys.stderr)
print("\x1eready")
pending=None
cancelled=False
schema={"type":"object","properties":{"text":{"type":"string"}},"required":["text"],"additionalProperties":False}
input_schema=dict(schema,properties={"text":{"type":"string"},"wait":{"type":"boolean"}},required=["text","wait"])
for line in sys.stdin:
 q=json.loads(line)
 m=q["method"]
 p=q.get("params",{})
 if m=="notifications/cancelled":
  if pending is not None and p["requestId"]==pending:
   pending=None
   cancelled=True
  continue
 if "id" not in q: continue
 if m=="initialize":
  r={"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"box-python","version":"1"}}
 elif m=="tools/list":
  r={"tools":[{"name":"lookup","description":"cancelled" if cancelled else "uppercase","inputSchema":input_schema,"outputSchema":schema}]}
 elif m=="tools/call" and p["name"]=="lookup":
  text=p["arguments"]["text"]
  if p["arguments"]["wait"]:
   pending=q["id"]
   continue
  r={"content":[{"type":"text","text":text.upper()}],"structuredContent":{"text":text.upper()}}
 else: break
 print(json.dumps({"jsonrpc":"2.0","id":q["id"],"result":r}))
`

// mTLS 升级后只转字节。禁用回显与换行转换，stderr 从协议流剥离。
func (s *boxService) relay(w http.ResponseWriter, ctx context.Context, id, op string, p Permit, b BoxBody, res BoxResponse) {
	var inst BoxInstance
	c := s.client
	if s.get(id+".binding", &inst) != nil || inst.SandboxID != b.Provider {
		w.WriteHeader(403)
		return
	}
	if _, e := s.dir.Lstat(id + ".retired"); !errors.Is(e, os.ErrNotExist) {
		w.WriteHeader(403)
		return
	}
	if ip, e := c.LookupSandboxIP(ctx, b.Provider); e == nil {
		inst.SandboxIP = ip
	} else {
		w.WriteHeader(403)
		return
	}
	proc, e := c.StartPTY(ctx, &inst, GuestPTYStart{OperationKey: p.Operation, Rows: 32, Cols: 160})
	if e != nil || proc.HandleID == "" {
		w.WriteHeader(502)
		return
	}
	handle := proc.HandleID
	defer func() {
		end, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		if st, e := c.KillProcess(end, &inst, handle); e == nil && st.Exited && !st.Running {
			// 仅证明进程已回收。业务结果由 Server 校验，断线查询不能伪造成功。
			res.Outcome = "failed"
			res.Result.Reason = "stdio_closed"
			_ = s.put(op+".receipt", res)
		}
	}()
	command := `stty raw -echo && exec /usr/local/bin/python3 -I -u -c 'exec(bytes.fromhex("` + hex.EncodeToString([]byte(stdioExample)) + `"))' 2>/dev/null` + "\n"
	if e = c.SendPTYInput(ctx, &inst, handle, []byte(command)); e != nil {
		w.WriteHeader(502)
		return
	}
	var cursor int64
	poll := func() ([]byte, error) {
		out, e := c.PollProcess(ctx, &inst, handle, cursor, 120)
		if e != nil || out.Exited || out.Cursor != cursor || out.NextCursor > 256<<10 {
			return nil, io.ErrUnexpectedEOF
		}
		raw, e := base64.StdEncoding.DecodeString(out.DataB64)
		if e != nil || out.NextCursor != cursor+int64(len(raw)) {
			return nil, io.ErrUnexpectedEOF
		}
		cursor = out.NextCursor
		return raw, nil
	}
	var boot []byte
	for !bytes.HasSuffix(boot, []byte("\x1eready\n")) {
		data, e := poll()
		if e != nil || len(boot) > 16<<10 {
			w.WriteHeader(502)
			return
		}
		boot = append(boot, data...)
	}
	conn, rw, e := http.NewResponseController(w).Hijack()
	if e != nil {
		return
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Unix(p.Expires, 0))
	if _, e = rw.WriteString("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: hisuda-stdio\r\n\r\n"); e != nil || rw.Flush() != nil {
		return
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	go func() {
		defer cancel()
		r := io.LimitReader(rw.Reader, 64<<10)
		buf := make([]byte, 4096)
		for {
			n, e := r.Read(buf)
			if n > 0 && c.SendPTYInput(ctx, &inst, handle, buf[:n]) != nil {
				return
			}
			if e != nil {
				return
			}
		}
	}()
	for ctx.Err() == nil {
		data, e := poll()
		if e != nil {
			return
		}
		if len(data) > 0 {
			if _, e = conn.Write(data); e != nil {
				return
			}
		}
	}
}

// 只接受静态动作和已绑定实例。拒绝用未知状态推断停机成功。
func (c *BoxClient) lifecycle(ctx context.Context, provider, action string, body any, out any) error {
	data, _ := json.Marshal(body)
	req, e := http.NewRequestWithContext(ctx, "POST", "https://"+c.MgmtAddr.String()+"/sandboxes/"+provider+"/"+action, bytes.NewReader(data))
	if e != nil {
		return e
	}
	req.Host = GatewayName
	req.Header.Set("X-API-Key", c.MgmtKey)
	req.Header.Set("Content-Type", "application/json")
	resp, e := c.mgmtHTTP.Do(req)
	if e != nil {
		return e
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 400 && resp.StatusCode < 500 {
		return guestRejected(resp.StatusCode)
	}
	if resp.StatusCode/100 != 2 {
		fmt.Fprintln(os.Stderr, "maintenance status", resp.StatusCode)
		return errors.New("maintenance_unknown")
	}
	if out != nil {
		return json.NewDecoder(io.LimitReader(resp.Body, 64<<10)).Decode(out)
	}
	return nil
}

func (s *boxService) maintain(ctx context.Context, inst *BoxInstance, a BoxAction, res *BoxResponse) error {
	c := s.client
	if e := c.lifecycle(ctx, inst.SandboxID, a.Action, struct{}{}, nil); e != nil {
		var rejected guestRejected
		if errors.As(e, &rejected) {
			return e
		}
		fmt.Fprintln(os.Stderr, "maintenance observation required", a.Action)
	}
	return s.observePower(ctx, inst, a, res)
}
func (s *boxService) observePower(ctx context.Context, inst *BoxInstance, a BoxAction, res *BoxResponse) error {
	c := s.client
	target := "paused"
	if a.Action == "resume" {
		target = "running"
	}

	for {
		state, e := c.GetSandboxStatus(ctx, inst.SandboxID)
		if e != nil {
			return e
		}
		if state == target {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if target == "running" {
		ip, e := c.LookupSandboxIP(ctx, inst.SandboxID)
		if e != nil {
			fmt.Fprintln(os.Stderr, "resume address unavailable")
			return e
		}
		inst.SandboxIP = ip
		probe, e := c.ProbeGuest(ctx, inst, false)
		for i := 0; i < 30 && e != nil && ctx.Err() == nil; i++ {
			time.Sleep(100 * time.Millisecond)
			probe, e = c.ProbeGuest(ctx, inst, false)
		}
		if e != nil || probe.UID != 1000 {
			fmt.Fprintf(os.Stderr, "resume probe failed %T uid=%d\n", e, probe.UID)
			return errors.New("resume_unconfirmed")
		}
		res.Result.Probe = &probe
	}
	return nil
}

func (a BoxAction) Checkpoint() bool {
	return a.Action == "snapshot" || a.Action == "clone" || a.Action == "fork"
}
func (a BoxAction) Replace() bool {
	return a.Action == "restore" || a.Action == "restart" || a.Action == "force_restart" || a.Action == "reset"
}

// 本机只支持冷磁盘恢复，描述符只保留来源、兼容性和引用，不序列化实例票据。
type checkpoint struct {
	Tenant, Box, Template, SnapshotID, Mode, Origin, Parent string
	Generation                                              int64
	Refs                                                    []BoxAction
}

func (cp checkpoint) digest() string {
	data, _ := json.Marshal(cp)
	return fmt.Sprintf("%x", sha256.Sum256(data))
}

func (c *BoxClient) checkDisk(ctx context.Context, inst *BoxInstance, refs []BoxAction) error {
	for _, a := range refs {
		if !a.Valid() || a.Action != "mount" {
			return guestRejected(400)
		}
		_, h, e := c.ReadFile(ctx, inst, a.Path)
		if e != nil || h != a.SHA {
			return guestRejected(409)
		}
	}
	return nil
}

// 从固定只读路径取得启动标识，避免把进程重连误报成整机重启。
func (c *BoxClient) bootID(ctx context.Context, b *BoxInstance, key string) (string, error) {
	st, e := c.StartProcess(ctx, b, GuestProcessStart{OperationKey: key, Cmd: "exec /bin/cat /proc/sys/kernel/random/boot_id", TimeoutMS: 2500})
	for e == nil && !st.Exited {
		st, e = c.PollProcess(ctx, b, st.HandleID, 0, 100)
	}
	raw, decodeErr := base64.StdEncoding.DecodeString(st.DataB64)
	boot := strings.TrimSpace(string(raw))
	if e != nil || decodeErr != nil || st.ExitCode != 0 || !identifier.MatchString(boot) {
		return "", errors.New("boot_unverified")
	}
	return boot, nil
}

// 在旧实例已确认不可运行前，不向 Cube 发替换创建请求。
func (s *boxService) swap(ctx context.Context, id string, p Permit, b BoxBody, inst *BoxInstance, res *BoxResponse) error {
	c, a := s.client, b.Action
	cp := checkpoint{Tenant: p.Tenant, Box: p.Resource, Template: c.Template, Generation: p.Generation, Origin: p.Effect, Refs: b.Refs}
	if state, e := c.GetSandboxStatus(ctx, b.Provider); e != nil || state != "running" {
		return errors.New("source_unconfirmed")
	}
	if ip, e := c.LookupSandboxIP(ctx, b.Provider); e == nil {
		inst.SandboxIP = ip
	} else {
		return e
	}
	if a.Replace() {
		before, e := c.bootID(ctx, inst, p.Operation+".before")
		if e != nil {
			return guestRejected(409)
		}
		res.Result.BeforeBoot = before
	}
	if a.Version != "" {
		if s.get("snapshot."+a.Version, &cp) != nil || cp.Tenant != p.Tenant || cp.Box != p.Resource || cp.Mode != "fs-only" || cp.Template != c.Template ||
			cp.digest() != a.SHA || !sandboxID.MatchString(cp.SnapshotID) {
			return guestRejected(409)
		}
		left, _ := json.Marshal(cp.Refs)
		right, _ := json.Marshal(b.Refs)
		if (len(cp.Refs) > 0 || len(b.Refs) > 0) && !bytes.Equal(left, right) {
			return guestRejected(409)
		}
		// 个人克隆和 Fork 均为离线分支，每个 Effect 一个独立引用，激活必须再走替换。
		cp.Parent = a.Version
		cp.Origin = p.Effect
	} else if a.Action != "reset" {
		if e := c.checkDisk(ctx, inst, b.Refs); e != nil {
			return e
		}
		if a.Action != "force_restart" {
			st, e := c.StartProcess(ctx, inst, GuestProcessStart{OperationKey: p.Operation, Cmd: "sync", TimeoutMS: 3000})
			if e != nil {
				return e
			}
			for !st.Exited {
				st, e = c.PollProcess(ctx, inst, st.HandleID, 0, 100)
				if e != nil {
					return e
				}
			}
			if st.ExitCode != 0 {
				return guestRejected(409)
			}
		}
		var remote struct{ SnapshotID, Mode string }
		if e := c.lifecycle(ctx, inst.SandboxID, "snapshots", map[string]string{"mode": "fs-only"}, &remote); e != nil {
			return e
		}
		if !sandboxID.MatchString(remote.SnapshotID) || remote.Mode != "fs-only" {
			return errors.New("snapshot_unverified")
		}
		cp.SnapshotID, cp.Mode = remote.SnapshotID, remote.Mode
	}
	if cp.SnapshotID != "" {
		if !c.hasSnapshot(ctx, cp.SnapshotID) {
			return guestRejected(409)
		}
		if e := s.put("snapshot."+p.Effect, cp); e != nil {
			return e
		}
		res.Result.SHA = cp.digest()
		res.Result.Version = p.Effect
		res.Result.Class = cp.Mode
	}
	if a.Checkpoint() {
		return nil
	}
	if e := s.put(id+".retired", p); e != nil {
		return e
	}
	if e := c.DestroyBox(ctx, b.Provider); e != nil {
		return e
	}
	state, e := c.GetSandboxStatus(ctx, b.Provider)
	if e != nil || state != "destroyed" {
		return errors.New("old_instance_unconfirmed")
	}
	next := fmt.Sprintf("%s.%s.%d", p.Tenant, p.Resource, p.Generation+1)
	if e := s.put(next+".create", p); e != nil {
		return e
	}
	fresh := *c
	if cp.SnapshotID != "" {
		fresh.Template = cp.SnapshotID
	}
	box, e := fresh.createBox(ctx, p.Operation, 1000, 1024, func(instance *BoxInstance) error { return s.put(next+".binding", instance) })
	if e != nil || box.SandboxID == b.Provider {
		return errors.New("replacement_unconfirmed")
	}
	res.Provider = box.SandboxID
	probe, e := c.ProbeGuest(ctx, box, false)
	if e != nil || probe.UID != 1000 || probe.GID != 1000 || c.checkDisk(ctx, box, b.Refs) != nil {
		return errors.New("replacement_unverified")
	}
	res.Result.Probe = &probe
	boot, e := c.bootID(ctx, box, p.Operation+".after")
	if e != nil || boot == res.Result.BeforeBoot {
		return errors.New("boot_unchanged")
	}
	res.Result.AfterBoot = boot
	return s.put("verified."+p.Effect, *res)
}

func (c *BoxClient) hasSnapshot(ctx context.Context, id string) bool {
	req, e := http.NewRequestWithContext(ctx, http.MethodGet, "https://"+c.MgmtAddr.String()+"/snapshots?name="+id, nil)
	if e != nil {
		return false
	}
	req.Host = GatewayName
	req.Header.Set("X-API-Key", c.MgmtKey)
	resp, e := c.mgmtHTTP.Do(req)
	if e != nil {
		return false
	}
	defer resp.Body.Close()
	var items []struct{ SnapshotID, Mode string }
	if resp.StatusCode != 200 || json.NewDecoder(io.LimitReader(resp.Body, 128<<10)).Decode(&items) != nil {
		return false
	}
	for _, item := range items {
		if item.SnapshotID == id && item.Mode == "fs-only" {
			return true
		}
	}
	return false
}
