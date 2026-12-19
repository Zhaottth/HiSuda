package live

import (
	"bytes"
	"encoding/json"
	"fmt"
	"github.com/Zhaottth/HiSuda/internal/host"
	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/coder/websocket"
	"image/png"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func desktopLab(t *testing.T, l *boxLab) {
	l.perform(t, openAction())

	l.c.expect(t, "/api/boxes", random(), actionBody(l.bot, l.bind(host.BoxAction{Action: "desktop"})), 403)
	fixture(t, "update app.grants set actions=actions||array['device.view','device.manage','device.control','desktop.open'],revision=revision+1 where revoked_at is null")
	l.c.expect(t, "/api/boxes", random(), actionBody(l.bot, l.bind(host.BoxAction{Action: "desktop", Locale: "../bad"})), 422)
	l.c.expect(t, "/api/boxes", random(), actionBody(l.bot, l.bind(host.BoxAction{Action: "connect", Locale: "en"})), 422)
	r := l.perform(t, host.BoxAction{Action: "desktop", Locale: desktopLocale()})
	t.Log("desktop", l.box, r.Class, r.SHA)

}
func TestT1701(t *testing.T) {
	t.Setenv("HISUDA_TEST_DESKTOP_LAB", "practice")
	l := realBox(t, false)
	defer l.destroy(t)
	desktopLab(t, l)
	l.c.expect(t, "/api/boxes", random(), actionBody(l.bot, l.bind(host.BoxAction{Action: "shell", Command: "id"})), 409)
	id := desktopID(t, l)
	path := "/api/devices/" + id + "/desktop"
	l.c.expect(t, path, random(), `{"version":1,"action":"frame","epoch":1,"purpose":"skydive"}`, 422)
	f := shot(t, l, id, 1)
	t.Log(f.At, f.Frame, f.Events)
	input := host.Desktop{Action: "input", Kind: "click", Frame: f.Frame, Epoch: 1, Seq: 1, X: int(f.Events[0]), Y: int(f.Events[1])}
	action(t, l, id, input, 403)
	deskControl(t, l, id, "take", 1, 200)
	input.Epoch = 2
	time.Sleep(510 * time.Millisecond)
	f = shot(t, l, id, 2)
	// 接管后用当前画面实测的靶心，不能复用上个代次的坐标。
	input.X, input.Y = int(f.Events[0]), int(f.Events[1])
	for i, k := range []string{"click", "double", "key", "down", "drag"} {
		input.Kind = k
		input.Key = 97
		input.Seq = int64(i + 1)
		input.Frame = f.Frame
		input.ToX = input.X + 60
		input.ToY = input.Y + 70
		next := action(t, l, id, input, 200)
		if next.Frame == f.Frame || next.Ack != input.Seq {
			t.Fatal("missing visible change", k, "prior", f.Events, "after", next.Events, "ack", next.Ack)
		}
		action(t, l, id, input, 409)
		t.Log(k, next.At, next.Frame, next.Events)
		f = next
	}
	if f.Events[2] != 5 || f.Events[3] != 5 || f.Events[4] != 1 || f.Events[5] != 1 || f.Events[6] < 1 {
		t.Fatal("unconfirmed events")
	}
	// 从实测窗口原点拖动 JWM 标题栏，重新截图验证坐标变换。
	input.X = int(f.Events[10]) + 160
	input.Y = int(f.Events[11]) - 10
	input.ToX = input.X + 112
	input.ToY = input.Y + 88
	input.Frame = f.Frame
	input.Seq++
	action(t, l, id, input, 200)
	time.Sleep(510 * time.Millisecond)
	moved := shot(t, l, id, 2)
	if moved.Events[10] == f.Events[10] || moved.Events[11] == f.Events[11] {
		t.Fatal("window did not move", moved.Events)
	}
	t.Log("moved", moved.Frame, moved.Events)
	input.Seq++
	action(t, l, id, input, 409)
	input.Epoch++
	action(t, l, id, input, 409)
	view(t, l, id, 2)
	if os.Getenv("HISUDA_T1701_WEB") == "chrome" {
		time.Sleep(350 * time.Millisecond)
		webDesktop(t, l, id, "control")
	} else {
		deskControl(t, l, id, "return", 2, 200)
	}
	workerDesktop(t, l, id)
	stopCheck(t, "select count(*) from app.sky_sessions", "0")
}
func view(t *testing.T, l *boxLab, id string, epoch int) {
	u := fmt.Sprintf("wss%s/api/devices/%s/%d/view", strings.TrimPrefix(l.c.url, "https"), id, epoch)
	ws, _, err := websocket.Dial(t.Context(), u, &websocket.DialOptions{HTTPClient: l.c.Client, HTTPHeader: map[string][]string{"Origin": {l.c.url}}})
	check(t, err)
	defer ws.CloseNow()
	_, raw, err := ws.Read(t.Context())
	check(t, err)
	if !bytes.HasPrefix(raw, []byte("RFB 003.")) {
		t.Fatal("missing RFB")
	}
	t.Logf("WSS %q", raw[:12])
}

type shotResult struct {
	Frame   string
	PNG     []byte
	At, Ack int64
	Events  []int64
}

func desktopID(t *testing.T, l *boxLab) string {
	var out struct{ Devices []struct{ ID string } }
	read(t, l.c.call(t, "/api/devices", "", "", 200), &out)
	if len(out.Devices) != 1 {
		t.Fatal("device count")
	}
	return out.Devices[0].ID
}
func shot(t *testing.T, l *boxLab, id string, epoch int64) shotResult {
	return action(t, l, id, host.Desktop{Action: "frame", Epoch: epoch}, 200)
}
func action(t *testing.T, l *boxLab, id string, a host.Desktop, status int) shotResult {
	t.Helper()
	in := map[string]any{"version": 1, "action": a.Action, "epoch": a.Epoch}
	if a.Action == "input" {
		in["seq"] = a.Seq
		in["kind"] = a.Kind
		in["key"] = a.Key
		in["frame"] = a.Frame
		in["x"] = a.X
		in["y"] = a.Y
		in["to_x"] = a.ToX
		in["to_y"] = a.ToY
	}
	b, _ := json.Marshal(in)
	r := l.c.call(t, "/api/devices/"+id+"/desktop", random(), string(b), status)
	var out shotResult
	read(t, r, &out)
	if status == 200 {
		img, e := png.Decode(bytes.NewReader(out.PNG))
		check(t, e)
		if img.Bounds().Dx() != 1920 || img.Bounds().Dy() != 1080 || len(out.Events) != 12 {
			t.Fatal("frame bounds")
		}
	}
	return out
}

func desktopLocale() string {
	switch os.Getenv("HISUDA_TEST_DESKTOP_LANG") {
	case "zh-TW", "en":
		return os.Getenv("HISUDA_TEST_DESKTOP_LANG")
	}
	return "zh-CN"
}

// 普通应用必须在真实空白实例中可用，不启动点击靶场。
func TestDesktopApps(t *testing.T) {
	l := realBox(t, false)
	defer l.destroy(t)
	desktopLab(t, l)
	id := desktopID(t, l)
	webDesktop(t, l, id, "apps")
	stopCheck(t, "select count(*) from app.sky_sessions", "0")
	stopCheck(t, "select count(*) from run.effects where kind='model'", "0")
}

// Chrome 只使用本专库刚创建的合成用户，通过标准输入传递短期会话，禁止持久化。
func webDesktop(t *testing.T, l *boxLab, id, mode string) {
	t.Helper()
	web, err := filepath.Abs("../../web/dist")
	check(t, err)
	l.args = append(l.args, "HISUDA_WEB_ROOT="+web)
	l.serve(t, "headless")
	u, err := url.Parse(l.c.url)
	check(t, err)
	var session []map[string]any
	for _, cookie := range l.c.Jar.Cookies(u) {
		session = append(session, map[string]any{"url": l.c.url, "name": cookie.Name, "value": cookie.Value, "secure": true, "httpOnly": true})
	}
	data, _ := json.Marshal(session)
	cmd := exec.Command("/mnt/c/Program Files/nodejs/node.exe", "../tests/e2e/desktop.cjs")
	cmd.Args = append(cmd.Args, mode, desktopLocale())
	cmd.Dir = "../../web"
	cmd.Stdin = bytes.NewReader(data)
	out, e := cmd.CombinedOutput()
	t.Log(string(out))
	check(t, e)
	want := "watch"
	if mode == "linked" {
		want = "stopped"
	}
	stopCheck(t, "select mode from app.devices where id='"+id+"'", want)
}

func workerDesktop(t *testing.T, l *boxLab, id string) {
	t.Helper()
	l.stop()
	for _, arg := range l.args {
		key, value, ok := strings.Cut(arg, "=")
		if ok {
			t.Setenv(key, value)
		}
	}
	t.Setenv("HISUDA_BOX_MODE", "headless")
	dest := "desktop://" + id + "/" + fixture(t, "select control_epoch from app.devices where id='"+id+"'")
	const goal = "请截取专用云桌面并校验摘要。"
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.Purpose != "work" {
			return decisionReply(s, `{"task_description":"核对桌面","actions":[{"op":"start"}],"reply":"我来核对。"}`)
		}
		if len(s.Messages) < 2 || !strings.Contains(s.Messages[1].Content, dest) || !strings.Contains(s.Messages[1].Content, "sha256") {
			t.Error("missing desktop receipt")
		}
		return runtime.ModelReply{FinishReason: "stop", Text: "云桌面核对完成。"}
	}}, "publish_complete")
	c.Jar = l.c.Jar
	l.c = c
	grantDM(t, l.bot)
	grantWorker(t, l.bot, 1)
	allowWork(t, l.bot, goal)
	fixture(t, "update app.grants set actions=actions||array['information.read.screenshot'],constraints=constraints||jsonb_build_object('work_read',jsonb_build_object('kind','screenshot','target','"+dest+"')),revision=revision+1 where constraints->>'bot'='"+l.bot+"'")
	room := fixture(t, "select default_dm_id from app.bots where id='"+l.bot+"'")
	time.Sleep(510 * time.Millisecond)
	src := postText(t, c, "/api/rooms/"+room+"/messages", goal)
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and body='云桌面核对完成。'", "1")
	stopCheck(t, "select count(*) from run.effects where tool_name='screenshot' and state='succeeded' and dispatch_generation=1 and receipt->>'effect'=id::text and receipt->>'sha256' ~ '^[0-9a-f]{64}$'", "1")
}
