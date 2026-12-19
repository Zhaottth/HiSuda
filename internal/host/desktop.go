package host

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"sync"
	"time"

	"github.com/Zhaottth/HiSuda/internal/desktop"
)

// 数据只经 mTLS、独立 PTY 和内存传递，不复用持久命令回执。
type Desktop struct {
	Batch   *desktop.Batch `json:"batch,omitempty"`
	Action  string         `json:"action"`
	Epoch   int64          `json:"epoch"`
	Screen  int64          `json:"screen"`
	Seq     int64          `json:"seq"`
	Expires int64          `json:"expires"`
	UntilMS int64          `json:"until_ms,omitempty"`
	MaxMS   int            `json:"max_ms,omitempty"`
	QuietMS int            `json:"quiet_ms,omitempty"`
	Frame   string         `json:"frame"`
	Kind    string         `json:"kind"`
	X       int            `json:"x"`
	Y       int            `json:"y"`
	ToX     int            `json:"to_x"`
	ToY     int            `json:"to_y"`
	Key     int            `json:"key"`
	Keys    []int          `json:"keys,omitempty"`
	Text    string         `json:"text,omitempty"`
	Data    []byte         `json:"data,omitempty"`
}
type deskStream struct {
	mu        sync.Mutex
	inst      *BoxInstance
	handle    string
	cursor    int64
	pending   []byte
	epoch     int64
	broken    bool
	interrupt string
	seen      map[string]int64
}

var desktops sync.Map
var errDesk = errors.New("desktop_unconfirmed")

func (s *boxService) bootDesktop(ctx context.Context, id string, p Permit, inst *BoxInstance, res *BoxResponse, locale string) error {
	path := os.Getenv("HISUDA_HOST_DESKTOP")
	// Chrome 桌面包上限 256 MiB。主机只保留一片，避免并发开机读入多份整包。
	file, e := os.Open(path)
	if e != nil {
		res.Result.Reason = "desktop_unconfigured"
		return errDesk
	}
	defer file.Close()
	st, e := file.Stat()
	if e != nil || !st.Mode().IsRegular() || st.Size() <= 0 || st.Size() > 256<<20 {
		res.Result.Reason = "desktop_unconfigured"
		return errDesk
	}
	h := sha256.New()
	buf := make([]byte, 700<<10)
	for i, left := 0, st.Size(); left > 0; i++ {
		data := buf[:min(left, int64(len(buf)))]
		if _, e = io.ReadFull(file, data); e != nil {
			res.Result.Reason = "bundle_rejected"
			return errDesk
		}
		h.Write(data)
		f, e := s.client.WriteFile(ctx, inst, fmt.Sprintf("h18/%03d", i), data, true)
		if e != nil || f.SHA256 != fmt.Sprintf("%x", sha256.Sum256(data)) {
			res.Result.Reason = "bundle_rejected"
			return errDesk
		}
		left -= int64(len(data))
	}
	hash := fmt.Sprintf("%x", h.Sum(nil))
	// 固定枚举重新校验，不拼入任意用户文本。
	switch locale {
	case "", "zh-CN", "zh-TW", "en":
	default:
		return errDesk
	}
	cmd := `exec /usr/local/bin/python3 -I -u -c 'import glob,io,tarfile,hashlib,os
with io.BytesIO() as b:
 h=hashlib.sha256()
 for name in sorted(glob.glob("h18/[0-9][0-9][0-9]")):
  with open(name,"rb") as src:data=src.read((700<<10)+1)
  assert len(data)<=700<<10 and b.tell()+len(data)<=256<<20
  h.update(data)
  b.write(data)
 assert h.hexdigest()=="` + hash + `"
 os.mkdir("/tmp/h18",0o700)
 b.seek(0)
 with tarfile.open(fileobj=b,mode="r|gz",bufsize=131072) as archive:
  archive.extractall("/tmp/h18",filter="data")
os.execv("/usr/local/bin/python3",["python3","-I","-u","/tmp/h18/run.py","` + locale + `"])'`
	proc, e := s.client.StartProcess(ctx, inst, GuestProcessStart{OperationKey: p.Operation, Cmd: cmd, TimeoutMS: 300000})
	if e != nil {
		return errDesk
	}
	var log []byte
	for !bytes.Contains(log, []byte("X11_READY")) {
		v, e := s.client.PollProcess(ctx, inst, proc.HandleID, int64(len(log)), 200)
		if e != nil || len(log) > 65536 {
			return errDesk
		}
		b, _ := base64.StdEncoding.DecodeString(v.DataB64)
		log = append(log, b...)
		if v.Exited {
			res.Result.Reason = "x11_failed"
			for _, msg := range []string{"Permission denied", "No such file", "not found", "xkbcomp", "failed to initialize", "ImportError", "Traceback", "Keyboard", "unrecognized option", "error while loading", "Fatal server error", "AssertionError", "TypeError", "XKB", "JWM:"} {
				if bytes.Contains(log, []byte(msg)) {
					res.Result.Reason += "_" + msg
				}
			}
			return errDesk
		}
	}
	// 普通桌面不生成练习窗口。仅验收 Host 显式启用靶场，客户请求不能选择。
	mode := "agent"
	if os.Getenv("HISUDA_HOST_DESKTOP_LAB") == "practice" {
		mode = "practice"
	}
	stream, err := s.newStream(ctx, inst, p.Effect, mode)
	if err != nil {
		res.Result.Reason = "agent_failed"
		return errDesk
	}
	// 独立控制 PTY 先通知旧代收束，避免排在视频或动作轮询后。
	urgent, err := s.newStream(ctx, inst, p.Effect+"-control", "interrupt")
	if err != nil {
		return errDesk
	}
	stream.interrupt = urgent.handle
	stream.seen = make(map[string]int64)
	desktops.Store(id, stream)
	res.Result.Class = "X11"
	res.Result.SHA = hash
	return nil
}
func (s *boxService) newStream(ctx context.Context, inst *BoxInstance, key, mode string) (*deskStream, error) {
	pr, e := s.client.StartPTY(ctx, inst, GuestPTYStart{OperationKey: key, Rows: 24, Cols: 80})
	if e != nil || pr.HandleID == "" || pr.Reused {
		return nil, errDesk
	}
	stream := &deskStream{inst: inst, handle: pr.HandleID}
	script := "stty raw -echo && exec /tmp/h18/ld --library-path /tmp/h18:/usr/local/lib /usr/local/bin/python3 -I -u /tmp/h18/agent.py " + mode + "\n"
	if s.client.SendPTYInput(ctx, inst, stream.handle, []byte(script)) != nil {
		return nil, errDesk
	}
	for len(stream.pending) < 8192 {
		if e = stream.poll(ctx, s.client, 80); e != nil {
			return nil, e
		}
		if _, rest, ok := bytes.Cut(stream.pending, []byte("ready\n")); ok {
			stream.pending = rest
			return stream, nil
		}
	}
	return nil, errDesk
}
func (d *deskStream) poll(ctx context.Context, c *BoxClient, ms int64) error {
	pr, e := c.PollProcess(ctx, d.inst, d.handle, d.cursor, ms)
	if e != nil || pr.Exited || pr.Cursor != d.cursor {
		return errDesk
	}
	data, e := base64.StdEncoding.DecodeString(pr.DataB64)
	if e != nil || int64(len(data))+d.cursor != pr.NextCursor {
		return errDesk
	}
	d.cursor = pr.NextCursor
	d.pending = append(d.pending, data...)
	return nil
}
func (s *boxService) desktopCall(ctx context.Context, w http.ResponseWriter, id string, b BoxBody, p Permit) {
	a := b.Desktop
	v, ok := desktops.Load(id)
	if !ok || v.(*deskStream).inst.SandboxID != b.Provider || a.Epoch < 1 || a.Expires != p.Expires {
		w.WriteHeader(409)
		return
	}
	if _, e := s.dir.Lstat(id + ".retired"); !errors.Is(e, os.ErrNotExist) {
		w.WriteHeader(409)
		return
	}
	d := v.(*deskStream)
	if a.Action == "stop_input" {
		if s.client.SendPTYInput(ctx, d.inst, d.interrupt, []byte(fmt.Sprintf("%d\n", a.Epoch+1))) != nil {
			w.WriteHeader(503)
			return
		}
		w.WriteHeader(200)
		return
	}
	if a.Action == "fence" {
		if s.client.SendPTYInput(ctx, d.inst, d.interrupt, []byte(fmt.Sprintf("%d\n", a.Epoch))) != nil {
			w.WriteHeader(503)
			return
		}
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.broken || a.Epoch < d.epoch || time.Now().Unix() >= p.Expires {
		w.WriteHeader(409)
		return
	}
	if a.Action == "action_batch" || a.Action == "trial" || a.Action == "record" || a.Action == "input" || a.Action == "private" {
		now := time.Now().Unix()
		for k, until := range d.seen {
			if until <= now {
				delete(d.seen, k)
			}
		}
		if d.seen[p.Operation] > now {
			w.WriteHeader(409)
			return
		}
		d.seen[p.Operation] = p.Expires
	}
	d.epoch = a.Epoch
	if a.Action == "view" {
		s.viewCall(ctx, w, id, d, a, p)
		return
	}
	// Guest 墙钟会漂移。先取单调时钟，再扣除整个测量往返，不跨机器相减。
	if a.Action == "action_batch" || a.Action == "trial" || a.Action == "input" || a.Action == "private" {
		end := time.Unix(p.Expires, 0)
		if a.Action == "action_batch" || a.Action == "trial" || a.Action == "input" && a.UntilMS != 0 {
			limit := int64(600)
			if a.Action == "action_batch" {
				if a.Batch == nil || len(a.Batch.Actions) == 0 || len(a.Batch.Actions) > 8 || len(a.Frame) != 64 {
					w.WriteHeader(409)
					return
				}
				_, limit = desktop.Pace(a.Batch.Speed)
				if limit == 0 {
					w.WriteHeader(409)
					return
				}
				// 批段限时从首次输入起算，传输和首帧复查另受短票过期限制。
				limit += 350
			}
			if a.UntilMS <= 0 || a.UntilMS > time.Now().Add(time.Duration(limit)*time.Millisecond).UnixMilli() {
				w.WriteHeader(409)
				return
			}
			if u := time.UnixMilli(a.UntilMS); u.Before(end) {
				end = u
			}
		}
		start := time.Now()
		var stamp struct{ At int64 }
		raw, e := s.exchange(ctx, d, &Desktop{Action: "clock", Epoch: a.Epoch})
		if e != nil || json.Unmarshal(raw, &stamp) != nil || stamp.At <= 0 {
			w.WriteHeader(502)
			return
		}
		left := time.Until(end) - time.Since(start)
		if left <= 0 {
			w.WriteHeader(409)
			return
		}
		a.UntilMS = (stamp.At + left.Nanoseconds()) / 1e6
	}
	raw, e := s.exchange(ctx, d, a)
	if e != nil {
		w.WriteHeader(502)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_, _ = w.Write(raw)
}
func (s *boxService) exchange(ctx context.Context, d *deskStream, a *Desktop) ([]byte, error) {
	msg, _ := json.Marshal(a)
	d.broken = true // 失联后不把迟到的上一条回执交给新请求。
	if s.client.SendPTYInput(ctx, d.inst, d.handle, append(msg, '\n')) != nil {
		return nil, errDesk
	}
	for !bytes.Contains(d.pending, []byte("\n")) {
		if len(d.pending) > 4<<20 || d.poll(ctx, s.client, 100) != nil {
			return nil, errDesk
		}
	}
	raw, tail, _ := bytes.Cut(d.pending, []byte("\n"))
	d.pending = tail
	if !json.Valid(raw) {
		return nil, errDesk
	}
	d.broken = false
	return raw, nil
}

func (s *boxService) viewCall(ctx context.Context, w http.ResponseWriter, id string, d *deskStream, a *Desktop, p Permit) {
	key := id + ".view"
	if a.Kind == "end" {
		if old, ok := desktops.LoadAndDelete(key); ok {
			v := old.(*deskStream)
			_, _ = s.client.KillProcess(ctx, v.inst, v.handle)
		}
		w.WriteHeader(200)
		return
	}
	var v *deskStream
	if a.Kind == "start" {
		if old, ok := desktops.LoadAndDelete(key); ok {
			ov := old.(*deskStream)
			_, _ = s.client.KillProcess(ctx, ov.inst, ov.handle)
		}
		ns, err := s.newStream(ctx, d.inst, p.Effect+"-view", "view")
		if err != nil {
			w.WriteHeader(502)
			return
		}
		ns.epoch = a.Epoch
		desktops.Store(key, ns)
		v = ns
	} else {
		raw, ok := desktops.Load(key)
		if !ok {
			w.WriteHeader(409)
			return
		}
		v = raw.(*deskStream)
		if v.epoch != a.Epoch {
			w.WriteHeader(409)
			return
		}
	}
	if len(a.Data) > 0 {
		if s.client.SendPTYInput(ctx, v.inst, v.handle, a.Data) != nil {
			desktops.Delete(key)
			_, _ = s.client.KillProcess(ctx, v.inst, v.handle)
			w.WriteHeader(502)
			return
		}
	}
	if v.poll(ctx, s.client, 80) != nil {
		desktops.Delete(key)
		_, _ = s.client.KillProcess(ctx, v.inst, v.handle)
		w.WriteHeader(502)
		return
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	if len(v.pending) > 0 {
		_, _ = w.Write(v.pending)
		v.pending = nil
	}
}
