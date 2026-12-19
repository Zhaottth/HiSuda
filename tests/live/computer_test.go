package live

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/url"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
)

// 同一隔离账户、同一私聊；从空箱开始，由子工作者申请桌面。
func computerLab(t *testing.T, main, vision runtime.ModelInterface) (*boxLab, string) {
	t.Helper()
	l := realBox(t, false)
	l.stop()
	for _, pair := range l.args {
		k, v, _ := strings.Cut(pair, "=")
		t.Setenv(k, v)
	}
	t.Setenv("HISUDA_BOX_MODE", "headless")
	c := dmClient(t, main, "publish_complete", func(db *runtime.Database) { db.ComputerModel = vision })
	c.Jar = l.c.Jar
	l.c = c
	room := fixture(t, "select default_dm_id from app.bots where id='"+l.bot+"'")
	grantDM(t, l.bot)
	grantWorker(t, l.bot, 2)
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['task.chat_text','dm.history','computer.work','device.view','device.manage','device.control','desktop.open'],
 constraints=(constraints-'work_hash')||'{"chat_room":"%s","work_tokens":32768,"computer_account":"%s","cost":1000000,"proofs":{"send":{"kind":"delivery","title":"回报桌面结果"}}}',revision=revision+1 where constraints->>'bot'='%s'`, room, runtime.DevAccount(random()), l.bot))
	return l, "/api/rooms/" + room + "/messages"
}

func closeComputerLab(t *testing.T, l *boxLab) {
	q := " from app.boxes where tenant_id=(select tenant_id from app.bots where id='" + l.bot + "') and observed_state<>'destroyed'"
	l.box = fixture(t, "select id"+q)
	if l.box != "" {
		l.gen, _ = strconv.ParseInt(fixture(t, "select generation"+q), 10, 64)
		l.destroy(t)
	}
}
func TestComputerChild(t *testing.T) {
	main := controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if len(s.ToolSpecs) != 1 || !strings.Contains(s.ToolSpecs[0].InputSchema, "computer") {
			t.Error("missing computer start")
			return runtime.ModelReply{}
		}
		return decisionReply(s, `{"task_description":"查看桌面","actions":[{"op":"start","mode":"computer"}],"reply":"收到"}`)
	}}
	vision := providers.DesktopVision{Work: func(ctx context.Context, s runtime.ModelSpec, raw []byte) ([]byte, error) {
		if !runtime.ComputerCurrent(ctx) || s.Purpose != "work" || s.Observation == nil || s.Observation.Continuous {
			t.Error("wrong route")
			return nil, fmt.Errorf("denied")
		}
		t.Log("computer frame", s.Observation.Sequence)
		message := `{"content":"已查看桌面。"}`
		reason := "stop"
		if s.Observation.Sequence == 1 {
			reason = "tool_calls"
			message = fmt.Sprintf(`{"tool_calls":[{"id":"shot","type":"function","function":{"name":"computer_screenshot","arguments":"{\"frame_id\":\"%s\"}"}}]}`, s.Observation.FrameID)
		}
		return []byte(fmt.Sprintf(`{"id":"%s","choices":[{"finish_reason":"%s","message":%s}],"usage":{"prompt_tokens":2100,"completion_tokens":42}}`, s.RequestID, reason, message)), nil
	}}
	l, path := computerLab(t, main, vision)
	defer closeComputerLab(t, l)
	src := postText(t, l.c, path, "请查看云电脑桌面，重新截图核对后回报。")
	root := fixture(t, "select origin from app.dm_inputs where source_id='"+src.ID+"'")
	for until := time.Now().Add(29 * time.Second); time.Now().Before(until); {
		state := fixture(t, "select state from run.tasks where root_id='"+root+"' and kind='work'")
		if state == "succeeded" {
			break
		}
		if state == "failed" || state == "waiting" {
			break
		}
		time.Sleep(450 * time.Millisecond)
	}
	if result := fixture(t, "select state||'/'||(checkpoint->'computer_steps')::text from run.tasks where root_id='"+root+"' and kind='work'"); result != `succeeded/["view", "screenshot", "view"]` {
		t.Error("worker", result, fixture(t, "select string_agg(action||':'||state,',') from run.effects"), fixture(t, "select string_agg(mode||':'||state,',') from run.runs"))
	}
	id := desktopID(t, l)
	stopCheck(t, "select count(*) from app.devices where id='"+id+"' and computer_run is not null", "0")
	if fixture(t, "select count(*) from app.sky_sessions where device='"+id+"'") != "0" || fixture(t, "select count(*) from app.computer_steps where outcome='confirmed' and device='"+id+"'") != "1" {
		t.Error("unexpected effects")
	}
	if fixture(t, "select count(*) from app.messages where body='已查看桌面。' and room_id=(select default_dm_id from app.bots where id='"+l.bot+"') and sender_kind='bot'") != "1" {
		t.Error("missing delivery")
	}
}

// 让隔离供应商阻塞在首帧，真实抢占不得再送图、输入或重放。
func TestComputerTakeover(t *testing.T) {
	main := controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		return decisionReply(s, `{"task_description":"查看桌面","actions":[{"op":"start","mode":"computer"}],"reply":"收到"}`)
	}}
	var calls atomic.Int32
	started, stopped := make(chan struct{}), make(chan struct{})
	vision := providers.DesktopVision{Work: func(ctx context.Context, s runtime.ModelSpec, raw []byte) ([]byte, error) {
		if calls.Add(1) != 1 {
			return nil, fmt.Errorf("replayed")
		}
		close(started)
		<-ctx.Done()
		close(stopped)
		return nil, ctx.Err()
	}}
	l, path := computerLab(t, main, vision)
	defer closeComputerLab(t, l)
	src := postText(t, l.c, path, "请查看云电脑桌面。")
	select {
	case <-started:
	case <-time.After(40 * time.Second):
		t.Fatal("missing frame")
	}
	id := desktopID(t, l)
	start := time.Now()
	deskControl(t, l, id, "take", 1, 200)
	select {
	case <-stopped:
		t.Log("model canceled", time.Since(start))
	case <-time.After(time.Second):
		t.Fatal("model still running")
	}
	deskControl(t, l, id, "return", 2, 200)
	time.Sleep(time.Second)
	if got := fixture(t, "select mode||'/'||control_epoch||'/'||input_seq from app.devices where id='"+id+"'"); got != "watch/3/0" {
		t.Fatal(got)
	}
	stopCheck(t, "select count(*) from app.computer_steps where device='"+id+"'", "0")
	stopCheck(t, "select count(*) from run.tasks t where goal->>'source'='"+src.ID+"' and kind='work' and app.task_public(t)->>'computer_fenced'='true'", "1")
	if calls.Load() != 1 {
		t.Fatal("repeated model request")
	}
}

// 浏览器只负责发一条私聊和切换控制权。阻塞模拟供应商，验证打断状态可见。
func TestComputerViewer(t *testing.T) {
	web, err := filepath.Abs("../../web/dist")
	check(t, err)
	t.Setenv("HISUDA_WEB_ROOT", web)
	main := controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		return decisionReply(s, `{"task_description":"查看桌面","actions":[{"op":"start","mode":"computer"}],"reply":"收到"}`)
	}}
	var calls atomic.Int32
	var canceled atomic.Bool
	vision := providers.DesktopVision{Work: func(ctx context.Context, s runtime.ModelSpec, raw []byte) ([]byte, error) {
		calls.Add(1)
		<-ctx.Done()
		canceled.Store(true)
		return nil, ctx.Err()
	}}
	l, _ := computerLab(t, main, vision)
	defer closeComputerLab(t, l)
	resp := l.c.call(t, "/", "", "", 200)
	spki := sha256.Sum256(resp.TLS.PeerCertificates[0].RawSubjectPublicKeyInfo)
	resp.Body.Close()
	u, err := url.Parse(l.c.url)
	check(t, err)
	var session []map[string]any
	for _, k := range l.c.Jar.Cookies(u) {
		session = append(session, map[string]any{"url": l.c.url, "name": k.Name, "value": k.Value, "httpOnly": true, "secure": true})
	}
	b, err := json.Marshal(map[string]any{"pin": base64.StdEncoding.EncodeToString(spki[:]), "chat": session,
		"target": fixture(t, "select name from app.bots where id='"+l.bot+"'"), "mode": "interrupt-local"})
	check(t, err)
	cmd := exec.Command("/mnt/c/Program Files/nodejs/node.exe", "../tests/e2e/computer.cjs")
	cmd.Dir = "../../web"
	cmd.Stdin = bytes.NewReader(b)
	out, e := cmd.CombinedOutput()
	t.Log(string(out))
	if e != nil {
		t.Log("states", fixture(t, "select string_agg(kind||'/'||state,',') from run.tasks where owner_bot_id='"+l.bot+"'"),
			fixture(t, "select string_agg(action||'/'||state,',') from run.effects where tenant_id=(select tenant_id from app.bots where id='"+l.bot+"')"))
	}
	check(t, e)
	if calls.Load() != 1 || !canceled.Load() {
		t.Fatal("model did not stop")
	}
	id := desktopID(t, l)
	stopCheck(t, "select count(*) from app.computer_steps where device='"+id+"'", "0")
	stopCheck(t, "select count(*) from app.sky_sessions where device='"+id+"'", "0")
	stopCheck(t, "select count(*) from app.desktop_transfers where device='"+id+"' and confirmed and reason in ('take','return')", "2")
}
