package live

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"image"
	"image/jpeg"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
)

// The private credential file and the cluster share a lifetime. The browser
// connects to the same verified TLS listener as the integration cases.
func TestWebSession(t *testing.T) {
	dir := os.Getenv("HISUDA_TEST_DIR")
	if dir == "" || os.Getenv("WEB_SESSION") == "" {
		t.Skip("requires isolated browser session")
	}
	web, e := filepath.Abs("../../web/dist")
	check(t, e)
	t.Setenv("HISUDA_WEB_ROOT", web)
	mode := os.Getenv("WEB_SESSION")
	prediction := mode == "prediction" || mode == "prediction-live"
	live := mode == "live" || mode == "prediction-live"
	task := os.Getenv("HISUDA_LIVE")
	if (!live && (task != "" || mode != "preview" && mode != "e2e" && !prediction)) ||
		(mode == "live" && task != "T09.03") || (mode == "prediction-live" && task != "T09.04") {
		t.Fatal("inconsistent browser test mode")
	}
	isolated := mode == "prediction-live" && os.Getenv("PREDICTION_CASE") == "isolated"
	if live && os.Getenv(runtime.DevKey) == "" {
		t.Fatal("missing test account")
	}
	var model runtime.ModelInterface
	if live && !isolated {
		model = providers.OpenAI{}
	} else {
		frames := frameProvider{script: func(ctx context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) error {
			key := s.RequestID
			parts := []string{"可以。先沿着湖边散步，", "再去附近的小店坐坐。"}
			wait := 350 * time.Millisecond
			// 当前消息已封装为单轮输入，旧的分帧回归仍按相同的测试数据验证。
			text := s.Messages[len(s.Messages)-1].Content
			var turn struct{ Inputs []struct{ Text string } }
			if json.Unmarshal([]byte(text), &turn) == nil && len(turn.Inputs) > 0 {
				text = turn.Inputs[len(turn.Inputs)-1].Text
			}
			switch text {
			case "断网测试":
				wait = time.Second
			case "中断测试":
				parts = []string{"只收到前半句"}
			case "空答测试":
				parts = nil
			case "周六想在杭州走走，别排得太满。":
				parts = []string{"那就只安排两个地方吧。上午去曲院风荷，沿着湖边慢慢走到郭庄。", "午饭后留点时间，在附近找家茶馆坐坐。"}
			case "如果下雨呢？":
				parts = []string{"可以去中国茶叶博物馆双峰馆区。", "等雨小了，再到旁边的茶园走走。"}
			case "想带相机去，几点的光线好？":
				parts = []string{"早上八点前比较柔和。", "从杨公堤一侧走，能拍到树影和水面的倒影。"}
			}
			if err := emit(runtime.ModelDelta{Text: rec(key, "open", `,"content_kind":"text"`)}); err != nil {
				return err
			}
			for i, part := range parts {
				if err := emit(runtime.ModelDelta{Text: rec(key, "append", fmt.Sprintf(`,"segment_seq":%d,"text":"%s"`, i+1, part))}); err != nil {
					return err
				}
				select {
				case <-ctx.Done():
					return ctx.Err()
				case <-time.After(wait):
				}
			}
			if len(parts) < 2 {
				return nil // Deliberately incomplete stream, with or without a prefix.
			}
			// 之前中断或空答的输入可能随本次一起投影，只核销最后一个回答。
			answered, err := json.Marshal(s.InputIDs[len(s.InputIDs)-1:])
			if err != nil {
				return err
			}
			return emit(runtime.ModelDelta{Text: rec(key, "seal", `,"last_segment_seq":2,"answered":`+string(answered))})
		}}
		if isolated {
			// Only this explicit test uses a published fixture pair as input.
			// The suggestion still goes through the original paid provider.
			frames.ModelInterface = &onePrediction{ModelInterface: providers.OpenAI{}}
			t.Log("isolated prediction: fixture source, one live completion")
		}
		model = frames
	}
	if prediction && !live {
		frames := model.(frameProvider)
		frames.ModelInterface = controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
			if s.Purpose != "composer_prediction" || len(s.ToolSpecs) != 0 {
				t.Error("unsealed prediction")
			}
			if s.Messages[len(s.Messages)-2].Content == "临近截止时的回答" {
				time.Sleep(1810 * time.Millisecond)
			}
			return runtime.ModelReply{FinishReason: "stop", Text: `{"suggestion":"那下午去哪里比较好？"}`}
		}}
		model = frames
	}
	c := dmClient(t, model, "publish_frames")
	credentials := map[string]string{"mode": mode}
	if isolated {
		credentials["isolated"] = "true"
	}
	if isolated || (mode == "prediction-live" && os.Getenv("PREDICTION_CASE") == "single") {
		credentials["single"] = "true"
	}
	for _, prefix := range []string{"", "other"} {
		email, pass := random()[:20]+"@example.invalid", random()
		credentials[prefix+"email"] = email
		credentials[prefix+"password"] = pass
		if prefix == "" {
			c.register(t, email, pass)
		} else {
			separate(t, c).register(t, email, pass)
		}
	}
	var main botResult
	for i, name := range []string{"hisuda", "数据分析", "信息检索", "任务执行"} {
		var row botResult
		read(t, c.call(t, bots, random(), fmt.Sprintf(`{"version":1,"name":"%s"}`, name), 201), &row)
		if i == 0 {
			main = row
		}
		fixture(t, "update app.bots set avatar='"+[]string{"圆角方形/晴空蓝", "圆形/麦芽金", "圆角三角/海松绿", "柔方形/鸢尾紫"}[i]+"' where id='"+row.Bot.ID+"'")
	}
	grantDM(t, main.Bot.ID)
	if prediction {
		grantPrediction(t, main.Bot.ID)
	}
	path := "/api/rooms/" + main.Bot.DM + "/messages"
	if !live {
		for i, body := range []string{"周六想在杭州走走，别排得太满。", "如果下雨呢？", "想带相机去，几点的光线好？"} {
			c.expect(t, path, random(), fmt.Sprintf(`{"version":1,"body":"%s"}`, body), 202)
			waitDM(t, i+1)
		}
		if mode == "preview" {
			fixture(t, "update app.grants set actions=array_remove(actions,'message.send'),constraints=constraints||'{\"execution\":false,\"cost\":0}',expires_at=null,revision=revision+1 where constraints->>'bot'='"+main.Bot.ID+"'")
		}
	}
	c.expect(t, "/api/account", "", "", 200)
	resp := c.call(t, "/", "", "", 200)
	spki := sha256.Sum256(resp.TLS.PeerCertificates[0].RawSubjectPublicKeyInfo)
	resp.Body.Close()
	credentials["pin"] = base64.StdEncoding.EncodeToString(spki[:])
	credentials["url"] = c.url
	u, e := url.Parse(c.url)
	check(t, e)
	if len(c.Jar.Cookies(u)) != 1 {
		t.Fatal("invalid session")
	}
	data, e := json.Marshal(credentials)
	check(t, e)
	check(t, os.WriteFile(filepath.Join(dir, "browser.json"), data, 0600))
	t.Logf("Browser ready %s pid=%d dir=%s", c.url, os.Getpid(), dir)
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGTERM, os.Interrupt)
	defer signal.Stop(stop)
	<-stop
	if mode == "e2e" {
		waitDM(t, 7)
		if counts := fixture(t, `select count(*) from app.messages;
select count(*) from app.messages where sender_kind='user' and reply_to_id is not null;
select count(*) from app.messages where sender_kind='bot' and reply_to_id is not null;
select count(*) from app.messages where state='interrupted';select count(*) from app.reservations where state='settled'`); counts != "13\n1\n6\n1\n7" {
			t.Fatal("expected three seeded and four manual turns with one user reply and one interrupted bubble", counts)
		}
	}
	if prediction {
		auditPredictionSession(t, live)
		return
	}
	if live {
		t.Log(fixture(t, `select f.id,f.request_id,f.receipt->>'provider',h.state,h.consumed_amount,f.receipt#>>'{usage,Input}',f.receipt#>>'{usage,Output}' from run.effects f join app.reservations h on h.effect_id=f.id`))
		if fixture(t, `select count(*) from run.effects where kind='model';select count(*) from app.reservations where state='settled';select count(*) from app.messages where sender_kind='bot' and state='published'`) != "1\n1\n1" {
			t.Fatal("one real browser turn required")
		}
	}
}

// Exercise account writes from two independent logins with the real low-privilege pool.
func TestWebAccess(t *testing.T) {
	c := dmClient(t, frameProvider{}, "publish_frames")
	email, pass := random()[:20]+"@example.invalid", random()
	c.register(t, email, pass)
	b := c.create(t, random()).Bot
	second := separate(t, c)
	second.expect(t, password, random(), second.form(t, email, pass, "login"), 200)
	outsider := separate(t, c)
	outsider.register(t, random()[:20]+"@example.invalid", random())
	foreign := outsider.create(t, random()).Bot
	type prefs struct {
		Version int
		Primary string `json:"primary_bot_id"`
		Reduced bool   `json:"reduce_motion"`
	}
	var current prefs
	get := func() { read(t, c.call(t, "/api/account", "", "", 200), &current) }
	get()
	if current.Version < 1 || current.Primary != "" {
		t.Fatal("preselected member")
	}
	patch := func(who client, k, body string) *http.Request {
		req, e := http.NewRequest("PATCH", who.url+"/api/account", strings.NewReader(body))
		check(t, e)
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Origin", who.url)
		req.Header.Set("Idempotency-Key", k)
		return req
	}
	apply := func(who client, k, body string, status int) prefs {
		r, e := who.Do(patch(who, k, body))
		check(t, e)
		defer r.Body.Close()
		if r.StatusCode != status {
			t.Fatalf("preference expected %d got %d", status, r.StatusCode)
		}
		var saved prefs
		if status == 200 {
			read(t, r, &saved)
		}
		return saved
	}
	choose := func(id string) string {
		return fmt.Sprintf(`{"version":1,"expected_revision":%d,"primary_bot_id":"%s"}`, current.Version, id)
	}
	apply(c, random(), choose(foreign.ID), 404)
	apply(c, random(), `{"version":1,"expected_revision":1,"reduce_motion":true,"reduce_motion":false}`, 422)
	apply(c, random(), `{"version":1,"expected_revision":1,"reduce_motion":null}`, 422)
	apply(c, random(), `{"version":1,"expected_revision":1,"primary_bot_id":"`+b.ID+`","reduce_motion":false}`, 422)
	k, body := random(), choose(b.ID)
	saved := apply(c, k, body, 200)
	if saved.Primary != b.ID || saved.Version != current.Version+1 || apply(second, k, body, 200) != saved {
		t.Fatal("unstable response")
	}
	apply(c, random(), body, 409)
	get()
	reduce := fmt.Sprintf(`{"version":1,"expected_revision":%d,"reduce_motion":true}`, current.Version)
	apply(c, k, reduce, 409)
	tasks := make(chan int, 2)
	for _, who := range []client{c, second} {
		req := patch(who, random(), reduce)
		go func() {
			resp, e := who.Do(req)
			if e != nil {
				tasks <- 0
				return
			}
			defer resp.Body.Close()
			tasks <- resp.StatusCode
		}()
	}
	a, d := <-tasks, <-tasks
	if !(a == 200 && d == 409 || a == 409 && d == 200) {
		t.Fatalf("concurrent preferences %d/%d", a, d)
	}
	get()
	if current.Primary != b.ID || !current.Reduced || current.Version != saved.Version+1 {
		t.Fatal("invalid resulting preferences")
	}
	grantDM(t, b.ID)
	path := "/api/rooms/" + b.DM + "/messages"
	c.expect(t, path, random(), `{"version":1,"body":"test","reply_to_id":"wrong"}`, 422)
	c.expect(t, path, random(), `{"version":1,"body":"test","reply_to_id":"`+foreign.ID+`"}`, 404)
	if fixture(t, "select count(*) from run.events") != "0" {
		t.Fatal("invalid reference dispatched")
	}
}

func TestAvatar(t *testing.T) {
	c := dmClient(t, frameProvider{}, "publish_frames")
	c.register(t, random()[:20]+"@example.invalid", random())
	outsider := separate(t, c)
	outsider.register(t, random()[:20]+"@example.invalid", random())
	bot := c.create(t, random()).Bot
	path := bots + "/" + bot.ID + "/avatar"
	type saved struct {
		Bot struct {
			ID, Avatar string
			Revision   int
		}
	}
	patch := func(actor client, key, payload string, status int) saved {
		req, e := http.NewRequest(http.MethodPatch, c.url+path, strings.NewReader(payload))
		check(t, e)
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Origin", c.url)
		req.Header.Set("Idempotency-Key", key)
		r, e := actor.Do(req)
		check(t, e)
		defer r.Body.Close()
		if r.StatusCode != status {
			t.Fatalf("avatar expected %d got %d", status, r.StatusCode)
		}
		var result saved
		if status == 200 {
			check(t, json.NewDecoder(r.Body).Decode(&result))
		}
		return result
	}
	body := func(revision int, photo []byte) string {
		return fmt.Sprintf(`{"version":1,"expected_revision":%d,"style":"圆形/晴空蓝","photo":"%s"}`, revision, base64.StdEncoding.EncodeToString(photo))
	}
	var source bytes.Buffer
	check(t, jpeg.Encode(&source, image.NewRGBA(image.Rect(0, 0, 512, 128)), nil))
	patch(c, random(), body(bot.Revision, source.Bytes()), 422)
	patch(c, random(), body(bot.Revision, []byte("<svg/>")), 422)
	patch(c, random(), body(bot.Revision, make([]byte, 70000)), 413)
	patch(c, random(), strings.Replace(body(bot.Revision, nil), "圆形/晴空蓝", "invalid", 1), 422)
	patch(c, random(), strings.Replace(body(bot.Revision, nil), `,"photo":""`, "", 1), 422)
	for _, invalid := range []string{`[]`, `[1,2]`, `"\n"`, `null`} {
		patch(c, random(), strings.Replace(body(bot.Revision, nil), `"photo":""`, `"photo":`+invalid, 1), 422)
	}
	source.Reset()
	check(t, jpeg.Encode(&source, image.NewRGBA(image.Rect(0, 0, 192, 192)), nil))
	source.WriteString("test-exif")
	k, payload := random(), body(bot.Revision, source.Bytes())
	patch(outsider, k, payload, 404)
	profile := patch(c, k, payload, 200)
	parts := strings.Split(profile.Bot.Avatar, "/")
	if profile.Bot.ID != bot.ID || profile.Bot.Revision != bot.Revision+1 || len(parts) != 3 || len(parts[2]) != 64 {
		t.Fatal("invalid avatar reference")
	}
	if patch(c, k, payload, 200) != profile {
		t.Fatal("receipt mismatch")
	}
	patch(c, random(), payload, 409)
	patch(c, k, body(bot.Revision, nil), 409)
	raw := path + "/" + parts[2]
	outsider.expect(t, raw, "", "", 404)
	separate(t, c).expect(t, raw, "", "", 401)
	resp := c.call(t, raw, "", "", 200)
	img, e := io.ReadAll(resp.Body)
	resp.Body.Close()
	check(t, e)
	if bytes.Contains(img, []byte("test-exif")) || resp.Header.Get("Content-Type") != "image/jpeg" || resp.Header.Get("Cache-Control") != "no-store" {
		t.Fatal("thumbnail not isolated")
	}
	cfg, e := jpeg.DecodeConfig(bytes.NewReader(img))
	check(t, e)
	if cfg.Width != 192 || cfg.Height != 192 {
		t.Fatal("invalid dimensions")
	}
	reset := patch(c, random(), body(profile.Bot.Revision, nil), 200)
	if reset.Bot.Avatar != "圆形/晴空蓝" || reset.Bot.Revision != profile.Bot.Revision+1 || patch(c, k, payload, 200) != profile {
		t.Fatal("reset or replay mismatch")
	}
	c.expect(t, raw, "", "", 404)
	fixture(t, "UPDATE app.grants SET actions=array_remove(actions,'bot.avatar'),revision=revision+1")
	patch(c, k, payload, 403)
	if fixture(t, "select count(*) from run.events;select count(*) from app.bots where avatar_jpeg is not null") != "0\n0" {
		t.Fatal("avatar side effects")
	}
}
