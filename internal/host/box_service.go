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
	Action     string `json:"action"`
	Box        string `json:"box_id,omitempty"`
	Generation int64  `json:"generation,omitempty"`
	CPU        int    `json:"cpu_millicores,omitempty"`
	Memory     int    `json:"memory_mib,omitempty"`
	Command    string `json:"command,omitempty"`
	Handle     string `json:"handle_id,omitempty"`
	Cursor     int64  `json:"cursor,omitempty"`
	Rows       uint16 `json:"rows,omitempty"`
	Cols       uint16 `json:"cols,omitempty"`
	Input      string `json:"input,omitempty"`
	Path       string `json:"path,omitempty"`
	Version    string `json:"version_id,omitempty"`
	SHA        string `json:"sha256,omitempty"`
	Task       string `json:"task_id,omitempty"`
}

func (a BoxAction) Valid() bool {
	basic := BoxAction{Action: a.Action, Box: a.Box, Generation: a.Generation}
	if a.Action == "open" {
		return a == (BoxAction{Action: "open", CPU: 1000, Memory: 1024})
	}
	if !identifier.MatchString(a.Box) || a.Generation < 1 {
		return false
	}
	switch a.Action {
	case "connect", "destroy", "probe":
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
	Process *GuestProcessInfo `json:"process,omitempty"`
	Probe   *GuestProbeResult `json:"probe,omitempty"`
	SHA     string            `json:"sha256,omitempty"`
	Version string            `json:"version_id,omitempty"`
	Class   string            `json:"classification,omitempty"`
	Reason  string            `json:"reason,omitempty"`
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
	if b.Query {
		res, e = s.reconcile(ctx, id, op, p, b)
		if e != nil {
			w.WriteHeader(404)
			return
		}
	} else {
		if b.Action.Action == "mount" && (len(b.Bytes) == 0 || len(b.Bytes) > MaxBoxFile || fmt.Sprintf("%x", sha256.Sum256(b.Bytes)) != b.Action.SHA) ||
			b.Action.Action != "mount" && len(b.Bytes) > 0 {
			w.WriteHeader(400)
			return
		}
		if s.put("effect."+p.Effect, boxIntent{p, b.Action, b.Provider}) != nil || s.put("operation."+p.Operation, p) != nil {
			w.WriteHeader(409)
			return
		}
		res = BoxResponse{Effect: p.Effect, Operation: p.Operation, Provider: b.Provider, Outcome: "succeeded"}
		if err := s.execute(ctx, id, p, b, &res); err != nil {
			// 未观察到成功回执时禁止用网络错误推断未执行。
			var rejected guestRejected
			if !errors.As(err, &rejected) || b.Action.Action == "open" || b.Action.Action == "destroy" {
				w.WriteHeader(502)
				return
			}
			res.Outcome = "failed"
			res.Result.Reason = "guest_rejected"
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
			return nil
		}
		state, e := c.GetSandboxStatus(ctx, b.Provider)
		if e != nil || state != "running" {
			return errors.New("box_unconfirmed")
		}
		ip, e := c.LookupSandboxIP(ctx, b.Provider)
		if e != nil || inst.SandboxIP != ip {
			return errors.New("box_identity_changed")
		}
	}
	var proc GuestProcessInfo
	var err error
	switch a.Action {
	case "open", "connect", "probe":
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
