//go:build linux

package host

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

const (
	guestMaxFileBytes   = MaxBoxFile // 与 Host 和卷合同一致
	guestMaxOutputBytes = 4 << 20    // 单命令输出缓冲硬上限 4 MiB
	guestMaxHandles     = 64
)

type guestProc struct {
	intent    [32]byte
	id        string
	opKey     string
	pid       int
	pgid      int
	tty       string
	ptmx      *os.File
	mu        sync.Mutex
	cond      *sync.Cond
	buf       []byte
	dropped   int64
	running   bool
	exited    bool
	killed    bool
	exitCode  int
	signalStr string
}

func (p *guestProc) appendOutput(b []byte) {
	if len(b) == 0 {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if len(p.buf)+len(b) > guestMaxOutputBytes {
		excess := len(p.buf) + len(b) - guestMaxOutputBytes
		if excess >= len(p.buf) {
			p.dropped += int64(len(p.buf))
			p.buf = nil
			if len(b) > guestMaxOutputBytes {
				p.dropped += int64(len(b) - guestMaxOutputBytes)
				b = b[len(b)-guestMaxOutputBytes:]
			}
		} else {
			p.dropped += int64(excess)
			p.buf = append([]byte(nil), p.buf[excess:]...)
		}
	}
	p.buf = append(p.buf, b...)
	p.cond.Broadcast()
}

func (p *guestProc) snapshot(cursor int64, wait time.Duration, reused bool) GuestProcessInfo {
	p.mu.Lock()
	defer p.mu.Unlock()
	if wait > 0 {
		deadline := time.Now().Add(wait)
		for p.running && int64(len(p.buf))+p.dropped <= cursor {
			rem := time.Until(deadline)
			if rem <= 0 {
				break
			}
			timer := time.AfterFunc(rem, func() {
				p.mu.Lock()
				p.cond.Broadcast()
				p.mu.Unlock()
			})
			p.cond.Wait()
			timer.Stop()
		}
	}
	total := p.dropped + int64(len(p.buf))
	if cursor < p.dropped {
		cursor = p.dropped
	}
	if cursor > total {
		cursor = total
	}
	chunk := p.buf[cursor-p.dropped:]
	return GuestProcessInfo{
		HandleID:   p.id,
		PID:        p.pid,
		PGID:       p.pgid,
		TTY:        p.tty,
		Reused:     reused,
		Running:    p.running,
		Exited:     p.exited,
		Killed:     p.killed,
		ExitCode:   p.exitCode,
		Signal:     p.signalStr,
		Cursor:     cursor,
		NextCursor: total,
		DataB64:    base64.StdEncoding.EncodeToString(chunk),
	}
}

type guestDaemon struct {
	launch    sync.Mutex
	workspace string
	mu        sync.Mutex
	token     string
	procs     map[string]*guestProc
	byOpKey   map[string]*guestProc
}

func newGuestDaemon(workspace string) *guestDaemon {
	d := &guestDaemon{
		workspace: workspace,
		procs:     map[string]*guestProc{},
		byOpKey:   map[string]*guestProc{},
	}
	return d
}

func (d *guestDaemon) checkAuth(r *http.Request) bool {
	d.mu.Lock()
	tok := d.token
	d.mu.Unlock()
	if tok == "" {
		return false
	}
	got := r.Header.Get(guestBoxTokenHeader)
	return len(got) == len(tok) && subtle.ConstantTimeCompare([]byte(got), []byte(tok)) == 1
}

func (d *guestDaemon) handleInit(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	raw, err := io.ReadAll(io.LimitReader(r.Body, 64<<10))
	if err != nil {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	var req struct {
		AccessToken string `json:"accessToken"`
	}
	if err := json.Unmarshal(raw, &req); err != nil {
		w.WriteHeader(400)
		return
	}
	canonical, _ := json.Marshal(req)
	tok := req.AccessToken
	if !bytes.Equal(canonical, raw) || len(tok) != 48 {
		w.WriteHeader(400)
		return
	}
	if _, err := hex.DecodeString(tok); err != nil {
		w.WriteHeader(400)
		return
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	// 单次初始化围栏：已绑定令牌后拒绝改写，同令牌重放保持幂等。
	if d.token != "" {
		if subtle.ConstantTimeCompare([]byte(d.token), []byte(tok)) != 1 {
			w.WriteHeader(http.StatusForbidden)
			return
		}
		w.WriteHeader(http.StatusNoContent)
		return
	}
	d.token = tok
	w.WriteHeader(http.StatusNoContent)
}

func (d *guestDaemon) resolveWorkdir(rel string) (string, error) {
	rel = strings.TrimSpace(rel)
	if rel == "" || rel == "." {
		return d.workspace, nil
	}
	if strings.HasPrefix(rel, "/") || strings.ContainsRune(rel, 0) {
		return "", errors.New("invalid_cwd")
	}
	clean := path.Clean(rel)
	if clean != rel || clean == ".." || strings.HasPrefix(clean, "../") {
		return "", errors.New("invalid_cwd")
	}
	root, err := os.OpenRoot(d.workspace)
	if err != nil {
		return "", err
	}
	defer root.Close()
	st, err := root.Stat(clean)
	if err != nil || !st.IsDir() {
		return "", errors.New("invalid_cwd")
	}
	return filepath.Join(d.workspace, clean), nil
}

func (d *guestDaemon) buildEnv(extra map[string]string) []string {
	merged := map[string]string{
		"PATH": "/usr/local/bin:/usr/bin:/bin",
		"HOME": "/home/sandbox",
		"USER": "sandbox",
		"TERM": "xterm-256color",
		"LANG": "C.UTF-8",
	}
	for k, v := range extra {
		if k == "" || k == "HISUDA_BOX_TOKEN" || strings.ContainsAny(k, "=\x00") {
			continue
		}
		merged[k] = v
	}
	out := make([]string, 0, len(merged))
	for k, v := range merged {
		out = append(out, k+"="+v)
	}
	sort.Strings(out)
	return out
}

func newGuestHandleID() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

func (d *guestDaemon) handleProcessStart(w http.ResponseWriter, r *http.Request) {
	var req GuestProcessStart
	if err := json.NewDecoder(io.LimitReader(r.Body, 64<<10)).Decode(&req); err != nil {
		http.Error(w, "invalid_request", http.StatusBadRequest)
		return
	}
	if req.OperationKey == "" || len(req.OperationKey) > 128 || strings.TrimSpace(req.Cmd) == "" {
		http.Error(w, "invalid_request", http.StatusBadRequest)
		return
	}
	cwd, err := d.resolveWorkdir(req.Cwd)
	if err != nil {
		http.Error(w, "invalid_cwd", http.StatusBadRequest)
		return
	}
	// Shell 与 PTY 共用启动锁，先核内容再启动，不能事后杀掉第二份执行。
	raw, _ := json.Marshal(req)
	intent := sha256.Sum256(raw)
	d.launch.Lock()
	defer d.launch.Unlock()
	d.mu.Lock()
	if existing, ok := d.byOpKey[req.OperationKey]; ok {
		d.mu.Unlock()
		if existing.intent != intent {
			http.Error(w, "operation_conflict", http.StatusConflict)
			return
		}
		writeGuestJSON(w, existing.snapshot(0, 0, true))
		return
	}
	if len(d.procs) >= guestMaxHandles {
		d.mu.Unlock()
		http.Error(w, "too_many_handles", http.StatusTooManyRequests)
		return
	}
	d.mu.Unlock()

	cmd := exec.Command("/bin/bash", "-lc", req.Cmd)
	cmd.Dir = cwd
	cmd.Env = d.buildEnv(req.Env)
	// 独立进程组确保取消时可以整树终止父进程与所有派生子进程。
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	pr, pw, err := os.Pipe()
	if err != nil {
		http.Error(w, "pipe_failed", http.StatusInternalServerError)
		return
	}
	cmd.Stdout = pw
	cmd.Stderr = pw
	if err := cmd.Start(); err != nil {
		_ = pr.Close()
		_ = pw.Close()
		http.Error(w, "start_failed", http.StatusInternalServerError)
		return
	}
	_ = pw.Close()

	gp := &guestProc{
		id:      newGuestHandleID(),
		opKey:   req.OperationKey,
		intent:  intent,
		pid:     cmd.Process.Pid,
		pgid:    cmd.Process.Pid,
		running: true,
	}
	gp.cond = sync.NewCond(&gp.mu)

	d.mu.Lock()
	d.procs[gp.id] = gp
	d.byOpKey[req.OperationKey] = gp
	d.mu.Unlock()

	go func() {
		buf := make([]byte, 8192)
		for {
			n, rerr := pr.Read(buf)
			if n > 0 {
				gp.appendOutput(buf[:n])
			}
			if rerr != nil {
				break
			}
		}
		_ = pr.Close()
		werr := cmd.Wait()
		gp.mu.Lock()
		gp.running = false
		gp.exited = true
		if werr != nil {
			var ee *exec.ExitError
			if errors.As(werr, &ee) {
				if ws, ok := ee.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
					gp.exitCode = 128 + int(ws.Signal())
					if gp.signalStr == "" {
						gp.signalStr = ws.Signal().String()
					}
				} else {
					gp.exitCode = ee.ExitCode()
				}
			} else {
				gp.exitCode = 1
			}
		}
		gp.cond.Broadcast()
		gp.mu.Unlock()
	}()

	if req.TimeoutMS > 0 {
		ms := req.TimeoutMS
		if ms > 300000 {
			ms = 300000
		}
		time.AfterFunc(time.Duration(ms)*time.Millisecond, func() {
			gp.mu.Lock()
			if gp.running && syscall.Kill(-gp.pgid, syscall.SIGKILL) == nil {
				gp.killed = true
				gp.signalStr = "SIGKILL"
			}
			gp.mu.Unlock()
		})
	}
	writeGuestJSON(w, gp.snapshot(0, 0, false))
}

func openLinuxPTY(rows, cols uint16) (master *os.File, slave *os.File, ttyName string, err error) {
	master, err = os.OpenFile("/dev/ptmx", os.O_RDWR|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, nil, "", err
	}
	var unlock int32
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, master.Fd(), uintptr(syscall.TIOCSPTLCK), uintptr(unsafe.Pointer(&unlock))); errno != 0 {
		_ = master.Close()
		return nil, nil, "", errno
	}
	var ptn uint32
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, master.Fd(), uintptr(syscall.TIOCGPTN), uintptr(unsafe.Pointer(&ptn))); errno != 0 {
		_ = master.Close()
		return nil, nil, "", errno
	}
	ttyName = fmt.Sprintf("/dev/pts/%d", ptn)
	slave, err = os.OpenFile(ttyName, os.O_RDWR|syscall.O_NOCTTY|syscall.O_CLOEXEC, 0)
	if err != nil {
		_ = master.Close()
		return nil, nil, "", err
	}
	if rows == 0 {
		rows = 24
	}
	if cols == 0 {
		cols = 80
	}
	ws := struct{ Rows, Cols, X, Y uint16 }{Rows: rows, Cols: cols}
	_, _, _ = syscall.Syscall(syscall.SYS_IOCTL, master.Fd(), uintptr(syscall.TIOCSWINSZ), uintptr(unsafe.Pointer(&ws)))
	return master, slave, ttyName, nil
}

func (d *guestDaemon) handlePTYStart(w http.ResponseWriter, r *http.Request) {
	var req GuestPTYStart
	if err := json.NewDecoder(io.LimitReader(r.Body, 64<<10)).Decode(&req); err != nil {
		http.Error(w, "invalid_request", http.StatusBadRequest)
		return
	}
	if req.OperationKey == "" || len(req.OperationKey) > 128 {
		http.Error(w, "invalid_request", http.StatusBadRequest)
		return
	}
	cwd, err := d.resolveWorkdir(req.Cwd)
	if err != nil {
		http.Error(w, "invalid_cwd", http.StatusBadRequest)
		return
	}
	// Shell 与 PTY 共用启动锁，先核内容再启动，不能事后杀掉第二份执行。
	raw, _ := json.Marshal(req)
	intent := sha256.Sum256(raw)
	d.launch.Lock()
	defer d.launch.Unlock()
	d.mu.Lock()
	if existing, ok := d.byOpKey[req.OperationKey]; ok {
		d.mu.Unlock()
		if existing.intent != intent {
			http.Error(w, "operation_conflict", http.StatusConflict)
			return
		}
		writeGuestJSON(w, existing.snapshot(0, 0, true))
		return
	}
	if len(d.procs) >= guestMaxHandles {
		d.mu.Unlock()
		http.Error(w, "too_many_handles", http.StatusTooManyRequests)
		return
	}
	d.mu.Unlock()

	master, slave, ttyName, err := openLinuxPTY(req.Rows, req.Cols)
	if err != nil {
		http.Error(w, "pty_open_failed", http.StatusInternalServerError)
		return
	}
	cmd := exec.Command("/bin/bash", "-i")
	cmd.Dir = cwd
	cmd.Env = d.buildEnv(req.Env)
	cmd.Stdin = slave
	cmd.Stdout = slave
	cmd.Stderr = slave
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Setctty: true, Ctty: 0}
	if err := cmd.Start(); err != nil {
		_ = slave.Close()
		_ = master.Close()
		http.Error(w, "pty_start_failed", http.StatusInternalServerError)
		return
	}
	_ = slave.Close()

	gp := &guestProc{
		id:      newGuestHandleID(),
		opKey:   req.OperationKey,
		intent:  intent,
		pid:     cmd.Process.Pid,
		pgid:    cmd.Process.Pid,
		tty:     ttyName,
		ptmx:    master,
		running: true,
	}
	gp.cond = sync.NewCond(&gp.mu)

	d.mu.Lock()
	d.procs[gp.id] = gp
	d.byOpKey[req.OperationKey] = gp
	d.mu.Unlock()

	go func() {
		buf := make([]byte, 8192)
		for {
			n, rerr := master.Read(buf)
			if n > 0 {
				gp.appendOutput(buf[:n])
			}
			if rerr != nil {
				break
			}
		}
		werr := cmd.Wait()
		_ = master.Close()
		gp.mu.Lock()
		gp.running = false
		gp.exited = true
		if werr != nil {
			var ee *exec.ExitError
			if errors.As(werr, &ee) {
				if ws, ok := ee.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
					gp.exitCode = 128 + int(ws.Signal())
					if gp.signalStr == "" {
						gp.signalStr = ws.Signal().String()
					}
				} else {
					gp.exitCode = ee.ExitCode()
				}
			} else {
				gp.exitCode = 1
			}
		}
		gp.cond.Broadcast()
		gp.mu.Unlock()
	}()
	writeGuestJSON(w, gp.snapshot(0, 0, false))
}

func (d *guestDaemon) getProc(id string) *guestProc {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.procs[id]
}

func (d *guestDaemon) handlePoll(w http.ResponseWriter, r *http.Request) {
	var req struct {
		HandleID string `json:"handle_id"`
		Cursor   int64  `json:"cursor"`
		WaitMS   int64  `json:"wait_ms"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&req); err != nil || req.HandleID == "" || req.Cursor < 0 {
		http.Error(w, "invalid_request", http.StatusBadRequest)
		return
	}
	gp := d.getProc(req.HandleID)
	if gp == nil {
		http.Error(w, "handle_not_found", http.StatusNotFound)
		return
	}
	wait := time.Duration(req.WaitMS) * time.Millisecond
	if wait > 5*time.Second {
		wait = 5 * time.Second
	}
	writeGuestJSON(w, gp.snapshot(req.Cursor, wait, false))
}

func (d *guestDaemon) handleKill(w http.ResponseWriter, r *http.Request) {
	var req struct {
		HandleID string `json:"handle_id"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&req); err != nil || req.HandleID == "" {
		http.Error(w, "invalid_request", http.StatusBadRequest)
		return
	}
	gp := d.getProc(req.HandleID)
	if gp == nil {
		http.Error(w, "handle_not_found", http.StatusNotFound)
		return
	}
	gp.mu.Lock()
	still := gp.running
	if still {
		if err := syscall.Kill(-gp.pgid, syscall.SIGKILL); err != nil {
			gp.mu.Unlock()
			http.Error(w, "stop_unconfirmed", http.StatusConflict)
			return
		}
		gp.killed = true
		gp.signalStr = "SIGKILL"
	}
	gp.mu.Unlock()
	if still {
		// 已有输出不能代替退出证据。
		deadline := time.Now().Add(3 * time.Second)
		for time.Now().Before(deadline) {
			gp.mu.Lock()
			done := gp.exited
			gp.mu.Unlock()
			if done {
				break
			}
			select {
			case <-r.Context().Done():
				return
			case <-time.After(10 * time.Millisecond):
			}
		}
	}
	writeGuestJSON(w, gp.snapshot(0, 0, false))
}

func (d *guestDaemon) handlePTYInput(w http.ResponseWriter, r *http.Request) {
	var req struct {
		HandleID string `json:"handle_id"`
		DataB64  string `json:"data_b64"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 64<<10)).Decode(&req); err != nil || req.HandleID == "" {
		http.Error(w, "invalid_request", http.StatusBadRequest)
		return
	}
	gp := d.getProc(req.HandleID)
	if gp == nil || gp.ptmx == nil {
		http.Error(w, "handle_not_found", http.StatusNotFound)
		return
	}
	data, err := base64.StdEncoding.DecodeString(req.DataB64)
	if err != nil {
		http.Error(w, "invalid_data", http.StatusBadRequest)
		return
	}
	if _, err := gp.ptmx.Write(data); err != nil {
		http.Error(w, "pty_write_failed", http.StatusGone)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (d *guestDaemon) handlePTYResize(w http.ResponseWriter, r *http.Request) {
	var req struct {
		HandleID string `json:"handle_id"`
		Rows     uint16 `json:"rows"`
		Cols     uint16 `json:"cols"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&req); err != nil || req.HandleID == "" || req.Rows == 0 || req.Cols == 0 {
		http.Error(w, "invalid_request", http.StatusBadRequest)
		return
	}
	gp := d.getProc(req.HandleID)
	if gp == nil || gp.ptmx == nil {
		http.Error(w, "handle_not_found", http.StatusNotFound)
		return
	}
	ws := struct{ Rows, Cols, X, Y uint16 }{Rows: req.Rows, Cols: req.Cols}
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, gp.ptmx.Fd(), uintptr(syscall.TIOCSWINSZ), uintptr(unsafe.Pointer(&ws))); errno != 0 {
		http.Error(w, "pty_resize_failed", http.StatusGone)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func validateWorkspaceRelPath(rel string) (string, error) {
	if rel == "" || strings.HasPrefix(rel, "/") || strings.ContainsRune(rel, 0) || strings.Contains(rel, "\\") {
		return "", errors.New("invalid_path")
	}
	clean := path.Clean(rel)
	if rel != clean || clean == "." || clean == ".." || strings.HasPrefix(clean, "../") || strings.HasPrefix(clean, "/") {
		return "", errors.New("invalid_path")
	}
	return clean, nil
}

func (d *guestDaemon) handleFileWrite(w http.ResponseWriter, r *http.Request) {
	var req GuestFileWrite
	// Base64 编码膨胀约 4/3，外层按 2 MiB 限流。
	if err := json.NewDecoder(io.LimitReader(r.Body, 2<<20)).Decode(&req); err != nil {
		http.Error(w, "invalid_request", http.StatusBadRequest)
		return
	}
	rel, err := validateWorkspaceRelPath(req.Path)
	if err != nil {
		http.Error(w, "invalid_path", http.StatusBadRequest)
		return
	}
	raw, err := base64.StdEncoding.DecodeString(req.DataB64)
	if err != nil || int64(len(raw)) > guestMaxFileBytes {
		http.Error(w, "invalid_payload", http.StatusBadRequest)
		return
	}
	sum := fmt.Sprintf("%x", sha256.Sum256(raw))
	if req.SHA256 != "" && !strings.EqualFold(req.SHA256, sum) {
		http.Error(w, "sha256_mismatch", http.StatusBadRequest)
		return
	}
	root, err := os.OpenRoot(d.workspace)
	if err != nil {
		http.Error(w, "workspace_unavailable", http.StatusInternalServerError)
		return
	}
	defer root.Close()
	if dir := path.Dir(rel); dir != "." {
		parts := strings.Split(dir, "/")
		cur := ""
		for _, part := range parts {
			if cur == "" {
				cur = part
			} else {
				cur += "/" + part
			}
			if err := root.Mkdir(cur, 0o755); err != nil && !errors.Is(err, os.ErrExist) {
				http.Error(w, "path_rejected", http.StatusBadRequest)
				return
			}
			if st, serr := root.Lstat(cur); serr != nil || !st.IsDir() || st.Mode()&os.ModeSymlink != 0 {
				http.Error(w, "path_rejected", http.StatusBadRequest)
				return
			}
		}
	}
	// 输入版本不可被同名挂载覆盖。由调用端显式选择新的相对路径。
	perm := os.FileMode(0o644)
	if req.ReadOnly {
		perm = 0o444
	}
	f, err := root.OpenFile(rel, os.O_CREATE|os.O_EXCL|os.O_WRONLY, perm)
	if err != nil {
		http.Error(w, "path_rejected", http.StatusBadRequest)
		return
	}
	_, werr := f.Write(raw)
	cerr := f.Close()
	if werr != nil || cerr != nil {
		_ = root.Remove(rel)
		http.Error(w, "write_failed", http.StatusInternalServerError)
		return
	}
	writeGuestJSON(w, GuestFileResult{Path: rel, Size: int64(len(raw)), SHA256: sum})
}

func (d *guestDaemon) handleFileRead(w http.ResponseWriter, r *http.Request) {
	var req GuestFileRead
	if err := json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&req); err != nil {
		http.Error(w, "invalid_request", http.StatusBadRequest)
		return
	}
	rel, err := validateWorkspaceRelPath(req.Path)
	if err != nil {
		http.Error(w, "invalid_path", http.StatusBadRequest)
		return
	}
	limit := req.MaxBytes
	if limit <= 0 || limit > guestMaxFileBytes {
		limit = guestMaxFileBytes
	}
	root, err := os.OpenRoot(d.workspace)
	if err != nil {
		http.Error(w, "workspace_unavailable", http.StatusInternalServerError)
		return
	}
	defer root.Close()
	for parent := path.Dir(rel); parent != "."; parent = path.Dir(parent) {
		item, e := root.Lstat(parent)
		if e != nil || !item.IsDir() || item.Mode()&os.ModeSymlink != 0 {
			http.Error(w, "path_rejected", 400)
			return
		}
	}
	st, err := root.Lstat(rel)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			http.Error(w, "not_found", http.StatusNotFound)
			return
		}
		http.Error(w, "path_rejected", http.StatusBadRequest)
		return
	}
	if st.Mode()&os.ModeSymlink != 0 || !st.Mode().IsRegular() {
		http.Error(w, "path_rejected", http.StatusBadRequest)
		return
	}
	if st.Size() > limit {
		http.Error(w, "file_too_large", http.StatusRequestEntityTooLarge)
		return
	}
	f, err := root.OpenFile(rel, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		http.Error(w, "path_rejected", http.StatusBadRequest)
		return
	}
	defer f.Close()
	actual, err := f.Stat()
	if err != nil || !actual.Mode().IsRegular() || !os.SameFile(st, actual) {
		http.Error(w, "file_changed", http.StatusConflict)
		return
	}
	raw, err := io.ReadAll(io.LimitReader(f, limit+1))
	if err != nil {
		http.Error(w, "read_failed", http.StatusInternalServerError)
		return
	}
	if int64(len(raw)) > limit {
		http.Error(w, "file_too_large", http.StatusRequestEntityTooLarge)
		return
	}
	writeGuestJSON(w, GuestFileResult{
		Path:    rel,
		Size:    int64(len(raw)),
		SHA256:  fmt.Sprintf("%x", sha256.Sum256(raw)),
		DataB64: base64.StdEncoding.EncodeToString(raw),
	})
}

func (d *guestDaemon) handleProbe(w http.ResponseWriter, r *http.Request) {
	names := make([]string, 0, len(r.Header))
	for k := range r.Header {
		names = append(names, strings.ToLower(k))
	}
	sort.Strings(names)
	writeGuestJSON(w, GuestProbeResult{
		UID:         os.Geteuid(),
		GID:         os.Getegid(),
		Workspace:   d.workspace,
		HeaderNames: names,
	})
}

func writeGuestJSON(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	_ = json.NewEncoder(w).Encode(v)
}

func (d *guestDaemon) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	switch r.URL.Path {
	case "/health":
		w.WriteHeader(http.StatusNoContent)
		return
	case "/init":
		d.handleInit(w, r)
		return
	}
	if !d.checkAuth(r) {
		w.WriteHeader(http.StatusForbidden)
		return
	}
	switch {
	case r.Method == http.MethodGet && r.URL.Path == "/probe":
		d.handleProbe(w, r)
	case r.Method == http.MethodPost && r.URL.Path == "/process/start":
		d.handleProcessStart(w, r)
	case r.Method == http.MethodPost && r.URL.Path == "/process/poll":
		d.handlePoll(w, r)
	case r.Method == http.MethodPost && r.URL.Path == "/process/kill":
		d.handleKill(w, r)
	case r.Method == http.MethodPost && r.URL.Path == "/pty/start":
		d.handlePTYStart(w, r)
	case r.Method == http.MethodPost && r.URL.Path == "/pty/input":
		d.handlePTYInput(w, r)
	case r.Method == http.MethodPost && r.URL.Path == "/pty/resize":
		d.handlePTYResize(w, r)
	case r.Method == http.MethodPost && r.URL.Path == "/files/write":
		d.handleFileWrite(w, r)
	case r.Method == http.MethodPost && r.URL.Path == "/files/read":
		d.handleFileRead(w, r)
	default:
		w.WriteHeader(http.StatusNotFound)
	}
}

// ServeGuest 仅运行在受隔离 Linux Guest 内，拒绝以 root 启动。
func ServeGuest(ctx context.Context, listenAddr, workspace string) error {
	if os.Geteuid() == 0 {
		return errors.New("guest_refuses_root")
	}
	// 镜像标记必须由 root 拥有。开发宿主上即使传入相同参数也不开放命令端口。
	marker, err := os.Lstat("/etc/hisuda-cube-guest")
	if err != nil || !marker.Mode().IsRegular() || marker.Mode().Perm() != 0444 || marker.Sys().(*syscall.Stat_t).Uid != 0 ||
		os.Geteuid() != 1000 || os.Getegid() != 1000 || listenAddr != "0.0.0.0:49983" || workspace != "/workspace" {
		return errors.New("guest_template_required")
	}
	if st, err := os.Lstat(workspace); err != nil || !st.IsDir() {
		return errors.New("missing_guest_workspace")
	}
	ln, err := net.Listen("tcp4", listenAddr)
	if err != nil {
		return errors.New("guest_listen_failed")
	}
	defer ln.Close()
	srv := &http.Server{
		Handler:           newGuestDaemon(workspace),
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       30 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       60 * time.Second,
		MaxHeaderBytes:    8192,
	}
	done := make(chan error, 1)
	go func() { done <- srv.Serve(ln) }()
	select {
	case <-ctx.Done():
		stop, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = srv.Shutdown(stop)
		return nil
	case err := <-done:
		if errors.Is(err, http.ErrServerClosed) {
			return nil
		}
		return err
	}
}
