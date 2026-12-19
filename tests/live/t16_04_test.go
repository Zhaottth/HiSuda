package live

import (
	"encoding/base64"
	"strings"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/host"
)

func (l *boxLab) output(t *testing.T, handle, until string) (string, *host.GuestProcessInfo) {
	t.Helper()
	var b strings.Builder
	var pos int64
	for end := time.Now().Add(10 * time.Second); time.Now().Before(end); {
		p := l.perform(t, host.BoxAction{Action: "poll", Handle: handle, Cursor: pos}).Process
		if p == nil || p.HandleID != handle || p.Cursor != pos {
			t.Fatal("process or cursor mismatch")
		}
		chunk, err := base64.StdEncoding.DecodeString(p.DataB64)
		check(t, err)
		if p.NextCursor != pos+int64(len(chunk)) {
			t.Fatal("output discontinuity")
		}
		pos = p.NextCursor
		b.Write(chunk)
		if p.Exited || until != "" && strings.Contains(b.String(), until) {
			return b.String(), p
		}
	}
	t.Fatal("output deadline")
	return "", nil
}
func (l *boxLab) shell(t *testing.T, cmd string, code int) string {
	t.Helper()
	p := l.perform(t, host.BoxAction{Action: "shell", Command: cmd}).Process
	if p == nil || p.HandleID == "" {
		t.Fatal("missing handle")
	}
	out, end := l.output(t, p.HandleID, "")
	if !end.Exited || end.Running || end.ExitCode != code {
		t.Fatalf("expected exit %d got %d", code, end.ExitCode)
	}
	return out
}
func (l *boxLab) kill(t *testing.T, handle string) {
	t.Helper()
	p := l.perform(t, host.BoxAction{Action: "kill", Handle: handle}).Process
	if p == nil || !p.Killed || p.Running || !p.Exited || p.Signal == "" {
		t.Fatal("kill unconfirmed")
	}
}

func TestT1604(t *testing.T) {
	l := realBox(t, false)
	l.perform(t, openAction())
	defer l.destroy(t)
	parent := t
	t.Run("background_command_cursor_idempotent_and_kill", func(t *testing.T) {
		key := random()
		a := host.BoxAction{Action: "shell", Command: `echo LINE1; sleep 0.2; echo LINE2; sleep 30`}
		id := l.submit(t, key, a)
		p := l.await(t, id).Result.Process
		if p == nil || p.HandleID == "" || p.PID <= 0 || p.PGID <= 0 || p.Reused {
			t.Fatal("missing new process")
		}
		l.serve(parent, "headless")
		if l.submit(t, key, a) != id {
			t.Fatal("repeated dispatch after restart")
		}
		q := l.await(t, id).Result.Process
		if q == nil || q.PID != p.PID || q.HandleID != p.HandleID {
			t.Fatal("changed handle")
		}
		a.Command = "echo unexpected"
		l.c.expect(t, "/api/boxes", key, actionBody(l.bot, l.bind(a)), 409)
		l.c.expect(t, "/api/boxes", random(), actionBody(l.other, l.bind(host.BoxAction{Action: "poll", Handle: p.HandleID})), 403)
		l.c.expect(t, "/api/boxes", random(), actionBody(l.other, l.bind(host.BoxAction{Action: "shell", Command: "true"})), 403)
		out, last := l.output(t, p.HandleID, "LINE2")
		if !last.Running || out != "LINE1\nLINE2\n" {
			t.Fatal("missing incremental output")
		}
		l.kill(t, p.HandleID)
	})
	t.Run("pty_interactive_resize_and_kill", func(t *testing.T) {
		p := l.perform(t, host.BoxAction{Action: "pty", Rows: 24, Cols: 80}).Process
		if p == nil || p.TTY == "" || !p.Running {
			t.Fatal("missing PTY")
		}
		l.perform(t, host.BoxAction{Action: "resize", Handle: p.HandleID, Rows: 40, Cols: 120})
		l.perform(t, host.BoxAction{Action: "input", Handle: p.HandleID, Input: "stty size; printf 'PTY_%s\\n' OK\n"})
		out, last := l.output(t, p.HandleID, "PTY_OK")
		if !strings.Contains(out, "40 120") || !strings.Contains(out, "PTY_OK") || !last.Running {
			t.Fatal("missing terminal result")
		}
		l.kill(t, p.HandleID)
	})
	t.Run("shell_exit", func(t *testing.T) {
		if l.shell(t, "printf done; exit 7", 7) != "done" {
			t.Fatal("wrong stdout")
		}
	})
}
