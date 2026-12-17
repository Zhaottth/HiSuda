package live

import (
	"bufio"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

type snapshot struct {
	Cursor   string
	Messages []struct {
		ID, Body, State string
		Seq             int `json:"room_seq"`
		Revision        int `json:"message_revision"`
	}
}

func snapshotOf(t *testing.T, c client, path string) snapshot {
	t.Helper()
	var s snapshot
	read(t, c.call(t, path, "", "", 200), &s)
	if s.Cursor == "" {
		t.Fatal("no cursor")
	}
	return s
}
func events(t *testing.T, c client, path, cursor string, status int) *http.Response {
	t.Helper()
	req, e := http.NewRequest("GET", c.url+strings.TrimSuffix(path, "messages")+"events", nil)
	check(t, e)
	req.Header.Set("Last-Event-ID", cursor)
	req.Header.Set("Origin", c.url)
	r, e := c.Do(req)
	check(t, e)
	if r.StatusCode != status {
		r.Body.Close()
		t.Fatalf("events expected %d received %d", status, r.StatusCode)
	}
	return r
}
func readTo(t *testing.T, c client, path string, n int, cursor string, status int) {
	t.Helper()
	req, e := http.NewRequest("PUT", c.url+strings.TrimSuffix(path, "messages")+"read", strings.NewReader(fmt.Sprintf(`{"version":1,"last_read_seq":%d,"cursor":"%s"}`, n, cursor)))
	check(t, e)
	req.Header.Set("Origin", c.url)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Idempotency-Key", random())
	r, e := c.Do(req)
	check(t, e)
	defer r.Body.Close()
	if r.StatusCode != status {
		t.Fatalf("read expected %d received %d", status, r.StatusCode)
	}
}

type frameProvider struct {
	runtime.ModelInterface
	script func(context.Context, runtime.ModelSpec, func(runtime.ModelDelta) error) error
}

func (p frameProvider) Stream(ctx context.Context, r *runtime.ModelRequest, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
	s, e := r.Claim()
	if e != nil || s.OutputMode != "publish_frames" || len(s.ToolSpecs) != 0 || len(s.Messages) != 2 || s.Messages[1].Role != "user" || s.ResponseSchema != s.RequestID {
		return runtime.ModelEnd{}, errors.New("bad projection")
	}
	reply := runtime.ModelReply{RequestID: s.RequestID, ProviderRequestID: "fixture-" + s.RequestID, Usage: runtime.Usage{State: "confirmed", Input: 300, Output: 100}, FinishReason: "stop", Text: "private protocol record"}
	e = p.script(ctx, s, emit)
	return runtime.ModelEnd{ModelReply: reply, State: "completed"}, e
}
func rec(key, op, fields string) string {
	return fmt.Sprintf(`{"v":1,"capability":"SendMessage","stream_key":"%s","op":"%s"%s}`, key, op, fields) + "\n"
}

func TestFrames(t *testing.T) {
	scripts := make(chan string, 1)
	ready := make(chan bool, 1)
	resume := make(chan bool, 1)
	provider := frameProvider{script: func(ctx context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) error {
		key := s.RequestID
		open := rec(key, "open", `,"content_kind":"text"`)
		part := rec(key, "append", `,"segment_seq":1,"text":"你好"`)
		seal := rec(key, "seal", `,"last_segment_seq":1`)
		need := rec(key, "need_tools", "")
		mode := <-scripts
		data := open + part
		switch mode {
		case "ok":
			data = open + open + part + part + seal + seal
		case "quiet":
			data = open + rec(key, "seal", `,"last_segment_seq":0`)
		case "early_tools":
			data = need
		case "late_tools":
			data += need
		case "conflict":
			data += strings.Replace(part, "你好", "world", 1)
		case "tail":
			data += seal + "{"
		case "duplicate":
			data = open + strings.Replace(part, `"v":1`, `"v":1,"v":1`, 1)
		case "wrong_type":
			data = open + strings.Replace(part, `"segment_seq":1`, `"segment_seq":true`, 1)
		case "surrogate":
			data = open + strings.Replace(part, "你好", `\uD800`, 1)
		case "no_lf":
			data += strings.TrimSpace(seal)
		case "wrong_stream":
			data = open + strings.Replace(part, key, "invalid", 1)
		case "before":
			data = open
		}
		for i := range len(data) {
			if err := emit(runtime.ModelDelta{Text: data[i : i+1]}); err != nil {
				return err
			}
		}
		if mode == "ok" || mode == "revoked" || mode == "before" || mode == "during" {
			ready <- true
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-resume:
			}
			if mode != "ok" {
				return emit(runtime.ModelDelta{Text: seal})
			}
		}
		return nil
	}}
	c := dmClient(t, provider, "publish_frames")
	path, bot := dmSetup(t, c)
	start := snapshotOf(t, c, path)
	events(t, c, path, start.Cursor+"x", 410).Body.Close()
	scripts <- "ok"
	accept(t, c, path)
	select {
	case <-ready:
	case <-time.After(4 * time.Second):
		t.Fatal("no barrier", fixture(t, "select state,last_error from run.events;select kind,state from run.effects"))
	}
	draft := snapshotOf(t, c, path)
	if len(draft.Messages) != 2 || draft.Messages[1].Body != "你好" || draft.Messages[1].State != "streaming" {
		t.Fatal("prefix")
	}
	readTo(t, c, path, 2, draft.Cursor, 409)
	resume <- true
	waitDM(t, 1)
	final := snapshotOf(t, c, path)
	if len(final.Messages) != 2 || final.Messages[1].State != "published" || final.Messages[1].ID != draft.Messages[1].ID {
		t.Fatal("finalization", fixture(t, "select state,receipt->>'reason' from run.effects"))
	}
	r := events(t, c, path, draft.Cursor, 200)
	scan := bufio.NewScanner(r.Body)
	found := false
	for scan.Scan() {
		if strings.HasPrefix(scan.Text(), "id: ") {
			if scan.Text() != "id: "+final.Cursor {
				t.Fatal("gap")
			}
			found = true
			break
		}
	}
	r.Body.Close()
	if !found {
		t.Fatal("no replay")
	}
	readTo(t, c, path, 2, draft.Cursor, 409)
	readTo(t, c, path, 2, final.Cursor, 200)
	if fixture(t, `select count(*) from run.effects where kind='product' and state='succeeded' and call_id is null`) != "1" {
		t.Fatal("wrong effect")
	}
	for i, mode := range []string{"quiet", "tail", "no_lf", "early_tools", "late_tools", "duplicate", "wrong_type", "surrogate", "wrong_stream", "conflict", "revoked"} {
		scripts <- mode
		input := accept(t, c, path)
		if mode == "revoked" {
			select {
			case <-ready:
			case <-time.After(4 * time.Second):
				t.Fatal("revocation timing")
			}
			fixture(t, "update app.grants set revision=revision+1 where constraints->>'bot'='"+bot+"'")
			resume <- true
		}
		waitDM(t, i+2)
		want := ""
		switch mode {
		case "tail", "no_lf", "late_tools", "conflict", "revoked":
			want = "interrupted"
		}
		if got := fixture(t, "select state from app.messages where reply_to_id='"+input.ID+"'"); got != want {
			t.Fatalf("%s got %s expected %s", mode, got, want)
		}
	}
	events(t, c, path, start.Cursor, 410).Body.Close()
}

func TestT0902(t *testing.T) {
	if os.Getenv("HISUDA_LIVE") != "T09.02" {
		t.Skip("requires explicit T09.02 live budget")
	}
	c := dmClient(t, nil, "publish_frames")
	path, _ := dmSetup(t, c)
	start := snapshotOf(t, c, path)
	r := events(t, c, path, start.Cursor, 200)
	defer r.Body.Close()
	begin := time.Now()
	c.expect(t, path, random(), `{"version":1,"body":"Name four seasons in English, in order starting from Spring. One season per append record. Put a space after each except the last. End every JSON line including seal with LF."}`, 202)
	var first time.Duration
	var prefix, final, id string
	scan := bufio.NewScanner(r.Body)
	for scan.Scan() {
		if !strings.HasPrefix(scan.Text(), "data: ") {
			continue
		}
		var m struct {
			ID, State, Body string
			Sender          string `json:"sender_kind"`
		}
		check(t, json.Unmarshal([]byte(scan.Text()[6:]), &m))
		if m.Sender != "bot" {
			continue
		}
		if first == 0 && m.State == "streaming" {
			first = time.Since(begin)
			prefix = m.Body
			id = m.ID
			t.Log("first", first, "bytes", len(prefix), fixture(t, "select state from run.effects where kind='model'"))
		}
		if id != m.ID || !strings.HasPrefix(m.Body, prefix) {
			t.Fatal("wrong stream")
		}
		if m.State != "streaming" {
			if m.State == "published" {
				final = m.Body
			}
			break
		}
	}
	waitDM(t, 1)
	t.Log("end", time.Since(begin), fixture(t, `select f.id,f.request_id,f.receipt->>'provider',h.state,h.consumed_amount,f.receipt#>>'{usage,Input}',f.receipt#>>'{usage,Output}',f.receipt->>'segments' from run.effects f join app.reservations h on h.effect_id=f.id;select state,receipt->>'reason' from run.effects where kind='product'`))
	if first == 0 || len(prefix) >= len(final) || !strings.Contains(final, "Spring") || !strings.Contains(final, "Winter") || fixture(t, "select count(*) from app.reservations where state='settled'") != "1" {
		t.Fatal("real public streaming unverified")
	}
}

func TestFrameInterruption(t *testing.T) {
	stage := make(chan string, 1)
	ready := make(chan bool, 1)
	model := frameProvider{script: func(ctx context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) error {
		key := s.RequestID
		data := rec(key, "open", `,"content_kind":"text"`)
		var mode string
		select {
		case <-ctx.Done():
			return ctx.Err()
		case mode = <-stage:
		}
		if mode != "before" {
			data += rec(key, "append", `,"segment_seq":1,"text":"prefix"`)
		}
		if mode == "finish" || mode == "sealed" {
			data += rec(key, "seal", `,"last_segment_seq":1`)
		}
		if e := emit(runtime.ModelDelta{Text: data}); e != nil {
			return e
		}
		if mode == "finish" {
			return nil
		}
		ready <- true
		select {
		case <-ctx.Done():
			// The late provider success has real metering but no authority to publish.
			return nil
		case <-time.After(4 * time.Second):
			return errors.New("missing_interrupt")
		}
	}}
	c := dmClient(t, model, "publish_frames")
	path, bot := dmSetup(t, c)
	for i, mode := range []string{"before", "during", "sealed"} {
		stage <- mode
		old := accept(t, c, path)
		select {
		case <-ready:
		case <-time.After(3 * time.Second):
			t.Fatal("no first frame")
		}
		stage <- "finish"
		next := accept(t, c, path)
		waitValue(t, "select count(*) from run.runs where state<>'active' and session_id=(select main_session_id from app.bots where id='"+bot+"')", fmt.Sprint(2*(i+1)))
		want := "interrupted"
		if mode == "before" {
			want = ""
		}
		if fixture(t, "select state from app.messages where reply_to_id='"+old.ID+"'") != want || fixture(t, "select state from app.messages where reply_to_id='"+next.ID+"'") != "published" {
			t.Fatal("interruption", mode)
		}
		if fixture(t, "select count(*) from app.reservations where state='settled' and tenant_id=(select tenant_id from app.bots where id='"+bot+"')") != fmt.Sprint(2*(i+1)) {
			t.Fatal("late usage lost")
		}
	}
}

func TestFrameRestart(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	if dir := os.Getenv("FRAME_TEST_CHILD"); dir != "" {
		c := dmClient(t, frameProvider{script: func(ctx context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) error {
			if err := emit(runtime.ModelDelta{Text: rec(s.RequestID, "open", `,"content_kind":"text"`) + rec(s.RequestID, "append", `,"segment_seq":1,"text":"committed"`)}); err != nil {
				return err
			}
			<-ctx.Done()
			return ctx.Err()
		}}, "publish_frames")
		path, _ := dmSetup(t, c)
		accept(t, c, path)
		for i := 0; i < 30; i++ {
			if len(snapshotOf(t, c, path).Messages) == 2 {
				break
			}
			time.Sleep(100 * time.Millisecond)
		}
		cert, e := os.ReadFile(os.Getenv("HISUDA_TLS_CERT"))
		check(t, e)
		check(t, os.WriteFile(filepath.Join(dir, "ready"), cert, 0600))
		<-t.Context().Done()
		return
	}
	dir := t.TempDir()
	cmd := exec.CommandContext(t.Context(), os.Args[0], "-test.run=^TestFrameRestart$")
	cmd.Env = append(os.Environ(), "FRAME_TEST_CHILD="+dir, "TMPDIR="+dir)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	check(t, cmd.Start())
	for i := 0; i < 60; i++ {
		if _, err := os.Stat(filepath.Join(dir, "ready")); err == nil {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	cert, e := os.ReadFile(filepath.Join(dir, "ready"))
	check(t, e)
	ca := x509.NewCertPool()
	if !ca.AppendCertsFromPEM(cert) {
		t.Fatal("certificate")
	}
	cli := http.Client{Timeout: time.Second, Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: ca}}}
	r, e := cli.Get("https://localhost:8000/health")
	check(t, e)
	r.Body.Close()
	tenant := fixture(t, "select tenant_id from app.messages where state='streaming'")
	if fixture(t, "select body from app.messages where state='streaming'") != "committed" {
		t.Fatal("missing prefix")
	}
	check(t, cmd.Process.Kill())
	if cmd.Wait() == nil {
		t.Fatal("expected abrupt termination")
	}
	c := dmClient(t, frameProvider{script: func(context.Context, runtime.ModelSpec, func(runtime.ModelDelta) error) error {
		t.Error("unexpected regeneration")
		return errors.New("unexpected_regeneration")
	}}, "publish_frames")
	c.expect(t, "/health", "", "", 200)
	for until := time.Now().Add(19 * time.Second); time.Now().Before(until); {
		if fixture(t, "select state from app.messages where sender_kind='bot' and tenant_id='"+tenant+"'") == "interrupted" {
			break
		}
		time.Sleep(300 * time.Millisecond)
	}
	scope := " where tenant_id='" + tenant + "'"
	if fixture(t, "select count(*) from app.messages"+scope+" and state='interrupted' and body='committed';select count(*) from run.effects"+scope+" and kind='model' and state='unknown';select count(*) from app.reservations"+scope+" and state='disputed';select count(*) from app.visible_events"+scope) != "1\n1\n1\n3" {
		t.Fatal("recovery or uncertain usage lost")
	}
}

func TestFrameAct(t *testing.T) {
	model := frameProvider{ModelInterface: controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if len(s.Messages) != 1 || s.OutputMode != "publish_complete" || s.Messages[0].Role != "user" {
			t.Error("crossed context")
		}
		return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "act", Name: "SendMessage", Arguments: `{"body":"42"}`}}
	}}, script: func(ctx context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) error {
		return emit(runtime.ModelDelta{Text: rec(s.RequestID, "need_tools", "")})
	}}
	c := dmClient(t, model, "publish_frames")
	path, bot := dmSetup(t, c)
	fixture(t, "update app.grants set actions=array_append(actions,'dm.act'),revision=revision+1 where constraints->>'bot'='"+bot+"'")
	accept(t, c, path)
	waitValue(t, "select count(*) from run.runs where state<>'active' and session_id=(select main_session_id from app.bots where id='"+bot+"')", "1")
	if fixture(t, "select count(distinct request_id) from app.usage where state='confirmed' and tenant_id=(select tenant_id from app.bots where id='"+bot+"'); select count(*) from app.messages where body='42' and sender_id='"+bot+"'") != "2\n1" {
		t.Fatal("Act admission", fixture(t, "select kind,state from run.effects"))
	}
}
