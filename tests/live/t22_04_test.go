package live

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
)

const identityStart = "/api/auth/links/start"
const identityFinish = "/api/auth/links/finish"

func TestT2204(t *testing.T) {
	t.Run("additional_identity_channels", func(t *testing.T) {
		t.Run("scope", identityScopes)
		t.Run("closed", func(t *testing.T) {
			c := customer(t)
			c.expect(t, identityStart, random(), `{"version":1,"channel":"email","action":"login"}`, 503)
			c.expect(t, identityFinish, random(), `{"version":1}`, 503)
			c.register(t, random()[:20]+"@example.invalid", random())
			c.expect(t, bots, "", "", 200)
			c.expect(t, identityStart, random(), `{"version":1,"channel":"sms","action":"bind"}`, 503)
		})
	})
	t.Run("model_protocols", func(t *testing.T) {
		t.Run("window_revoked", protocolWindow)
		t.Run("dedicated_refusal", testPricingDevice)
		t.Run("dispatch", protocolDispatch)
		t.Run("public_frames", testActionFrames)
		req, err := runtime.NewDevRequest("synthetic")
		check(t, err)
		if _, err = req.ClaimDispatch(); err == nil || err.Error() != "dispatch_required" {
			t.Fatal("unreserved dispatch")
		}
	})
}

// 只核对此次 Bot 的主会话，其他房间已有缓存不能计为本次安装的摘要。
func protocolWindow(t *testing.T) {
	seed := random()
	profile := providers.ProtocolProfile{Provider: "openai-chat", Endpoint: "http://127.0.0.1:1", Account: runtime.DevAccount(seed),
		Model: runtime.DevModel, Version: runtime.DevVersion, Purpose: "dm.reply", Stream: true, Meter: true, Cancel: true,
		WindowBytes: 32768, MaxOutput: 512, Authorize: func(runtime.ModelSpec) bool { return true }, Observe: func(runtime.ModelSpec, runtime.Usage) {}}
	p, err := providers.NewIsolatedProtocols(profile)
	check(t, err)
	entered, release := make(chan struct{}), make(chan struct{})
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.OutputMode != "context.compact" {
			return workReply(s)
		}
		if e := p.ValidateModel(s); e != nil || s.ClosedPairs < 1 || s.WindowRef == "" {
			t.Error("compact profile", e)
		}
		close(entered)
		select {
		case <-release:
		case <-t.Context().Done():
		}
		return runtime.ModelReply{FinishReason: "stop", Text: `{"summary":"late"}`}
	}}, "publish_complete", func(d *runtime.Database) { t.Setenv(runtime.DevKey, seed) })
	path, bot := dmSetup(t, c)
	historyAccess(t, bot, true)
	session := "(select main_session_id from app.bots where id='" + bot + "')"
	runs := "select count(*) from run.runs where session_id=" + session + " and state<>'active'"
	for i := 1; i <= 3; i++ {
		postText(t, c, path, strings.Repeat("蓝天 blue. ", 65))
		if i < 3 {
			waitValue(t, runs, fmt.Sprint(i))
		}
	}
	select {
	case <-entered:
	case <-time.After(4 * time.Second):
		t.Fatal("missing compact request")
	}
	fixture(t, "update app.messages set message_revision=message_revision+1 where seq=1 and room_id=(select default_dm_id from app.bots where id='"+bot+"')")
	close(release)
	waitValue(t, runs, "3")
	stopCheck(t, "select count(*) from run.sessions where id="+session+" and frozen_prefix is not null", "0")
	stopCheck(t, "select count(*) from app.messages where sender_id='"+bot+"'", "2")
}

func protocolDispatch(t *testing.T) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		in, _ := io.ReadAll(r.Body)
		if !strings.Contains(string(in), `"name":"TaskAction"`) || r.Header.Get("Authorization") != "" {
			t.Error("invalid protocol")
		}
		w.Header().Set("Content-Type", "text/event-stream")
		w.Header().Set("X-Request-Id", random())
		data := nativeAction(`{"task_description":"","actions":[],"reply":"合成回复"}`, calls.Add(1) == 1)
		io.WriteString(w, strings.ReplaceAll(data, `"model":"m"`, `"model":"`+runtime.DevModel+`"`))
	}))
	defer srv.Close()
	// 只向隔离进程提供本次随机的合成账户标识，不加载外部配置。
	seed := random()
	profile := providers.ProtocolProfile{Provider: "openai-responses", Endpoint: srv.URL, Model: runtime.DevModel, Version: runtime.DevVersion + "+responses-send-v1",
		Account: runtime.DevAccount(seed), Purpose: "dm.reply", Stream: true, Tools: true, Meter: true, Cancel: true, WindowBytes: 32768, MaxOutput: 512,
		Authorize: func(s runtime.ModelSpec) bool { return s.AudienceScopeRef != "" }, Observe: func(runtime.ModelSpec, runtime.Usage) {}}
	p, e := providers.NewIsolatedProtocols(profile)
	check(t, e)
	c := dmClient(t, p, "publish_complete", func(d *runtime.Database) { t.Setenv(runtime.DevKey, seed) })
	path, bot := dmSetup(t, c)
	enableAction(t, bot, "")
	m := postText(t, c, path, "合成消息")
	waitValue(t, "select body from app.messages where reply_to_id='"+m.ID+"'", "合成回复")
	stopCheck(t, "select count(*) from app.usage where purpose='dm.reply' and tenant_id=(select tenant_id from app.bots where id='"+bot+"')", "1")
	key := random()
	var unknown accepted
	read(t, c.call(t, path, key, question, 202), &unknown)
	waitValue(t, "select state from run.effects where kind='model' and root_id=(select origin from app.dm_inputs where source_id='"+unknown.ID+"')", "unknown")
	c.expect(t, path, key, question, 202)
	stopCheck(t, "select count(*) from app.messages where reply_to_id='"+unknown.ID+"'", "0")
	if calls.Load() != 2 {
		t.Fatal("unknown request repeated")
	}
}

func identityScopes(t *testing.T) {
	var mu sync.Mutex
	proofs := map[string]runtime.IdentityAssertion{}
	sent := 0
	const addr = "same@example.invalid"
	cfg := func(d *runtime.Database) {
		d.TestChannels = map[string]runtime.IdentityChannel{}
		for _, channel := range []string{"sms", "email", "wechat", "alipay", "apple", "google"} {
			for _, kind := range []string{"login", "payment", "connection"} {
				k := channel + "/" + kind
				d.TestChannels[k] = runtime.IdentityChannel{Issuer: "isolated/" + channel, Audience: k,
					Start: func(_ context.Context, target, state, nonce string) error {
						mu.Lock()
						defer mu.Unlock()
						sent++
						proofs[state] = runtime.IdentityAssertion{Nonce: nonce, Issuer: "isolated/" + channel, Audience: k, Subject: target, Email: addr}
						if target == "unknown@example.invalid" {
							return context.DeadlineExceeded
						}
						return nil
					},
					Verify: func(_ context.Context, state, code string) (runtime.IdentityAssertion, error) {
						mu.Lock()
						defer mu.Unlock()
						a := proofs[state]
						switch code {
						case "bad-nonce":
							a.Nonce = "wrong"
						case "bad-aud":
							a.Audience = "other"
						case "bad-issuer":
							a.Issuer = "other"
						default:
							if a.Subject == "" {
								a.Subject = code
							} else if code != "verified" {
								return a, fmt.Errorf("invalid code")
							}
						}
						return a, nil
					}}
			}
		}
	}
	c := dmClient(t, controlledDM{}, "publish_complete", cfg)
	c.register(t, addr, random())
	b := c.create(t, random()).Bot.ID
	other := separate(t, c)
	other.register(t, "other@example.invalid", random())
	anon := separate(t, c)
	start := func(cl client, ch, act, target, bot string, expected int) string {
		t.Helper()
		body := fmt.Sprintf(`{"version":1,"channel":%q,"action":%q,"target":%q,"bot":%q}`, ch, act, target, bot)
		key := random()
		if expected != 200 {
			cl.expect(t, identityStart, key, body, expected)
			return ""
		}
		var v struct{ State string }
		read(t, cl.call(t, identityStart, key, body, 200), &v)
		if len(v.State) != 64 {
			t.Fatal("state")
		}
		cl.expect(t, identityStart, key, body, 409)
		return v.State
	}
	finish := func(cl client, state, code string, expected int) {
		t.Helper()
		cl.expect(t, identityFinish, random(), fmt.Sprintf(`{"version":1,"state":%q,"code":%q}`, state, code), expected)
	}
	start(anon, "wechat", "bind", "", "", 401)
	start(other, "wechat", "connection", "", b, 404)
	start(c, "wechat", "payment", "", b, 422)
	// 同一邮箱提示不能登录或合户。支付和 Bot 的票据没有登录资格。
	for _, act := range []string{"payment", "connection"} {
		bot := ""
		if act == "connection" {
			bot = b
		}
		state := start(c, "wechat", act, "", bot, 200)
		finish(other, state, "wx1", 401)
		finish(c, state, "wx1", 200)
		finish(c, state, "wx1", 401)
		finish(anon, start(anon, "wechat", "login", "", "", 200), "wx1", 401)
		finish(c, start(c, "wechat", "revoke_"+act, "", bot, 200), "wx1", 200)
		finish(c, start(c, "wechat", "revoke_"+act, "", bot, 200), "wx1", 403)
	}
	if fixture(t, "select count(*) from app.external_grants where revoked_at is null") != "0" {
		t.Fatal("unrevoked grant")
	}
	expired := start(c, "email", "bind", "expired@example.invalid", "", 200)
	fixture(t, "update app.link_challenges set expires_at=now()-interval '1 second' where attempts=0")
	finish(c, expired, "verified", 401)
	wrong := start(c, "email", "bind", "bad@example.invalid", "", 200)
	finish(c, wrong, "bad", 401)
	finish(c, wrong, "verified", 401)
	for _, bad := range []string{"bad-aud", "bad-issuer", "bad-nonce"} {
		state := start(c, "google", "bind", "", "", 200)
		finish(c, state, bad, 401)
		finish(c, state, "g1", 401)
	}
	for _, ch := range []string{"email", "sms", "wechat", "alipay", "apple", "google"} {
		target, code := "", ch+"-id"
		if ch == "email" {
			target, code = addr, "verified"
		}
		if ch == "sms" {
			target, code = "+886900000001", "verified"
		}
		finish(c, start(c, ch, "bind", target, "", 200), code, 200)
		finish(other, start(other, ch, "bind", target, "", 200), code, 409)
		logged := separate(t, c)
		finish(logged, start(logged, ch, "login", target, "", 200), code, 200)
		logged.expect(t, bots+"/"+b, "", "", 200)
		if ch == "sms" {
			continue
		}
		finish(c, start(c, ch, "unbind", target, "", 200), code, 200)
		logged.expect(t, bots, "", "", 401)
		finish(anon, start(anon, ch, "login", target, "", 200), code, 401)
	}
	finish(c, start(c, "sms", "replace", "+886900000002", "", 200), "verified", 200)
	finish(anon, start(anon, "sms", "recover", "+886900000001", "", 200), "verified", 401)
	finish(anon, start(anon, "sms", "recover", "+886900000002", "", 200), "verified", 200)
	anon.expect(t, bots+"/"+b, "", "", 200)
	c.expect(t, bots, "", "", 401)
	// 最后一个可恢复凭据不得解绑，过期强认证不能换绑。
	fixture(t, "update app.identities set state='disabled' where provider='password' and user_id=(select owner_user_id from app.bots where id='"+b+"')")
	finish(anon, start(anon, "sms", "unbind", "+886900000002", "", 200), "verified", 403)
	anon.expect(t, bots+"/"+b, "", "", 200)
	fixture(t, "update app.auth_sessions set created_at=now()-interval '6 minutes' where user_id=(select owner_user_id from app.bots where id='"+b+"')")
	start(anon, "sms", "replace", "+886900000003", "", 401)
	failed := `{"version":1,"channel":"email","action":"login","target":"unknown@example.invalid"}`
	key := random()
	c.expect(t, identityStart, key, failed, 503)
	c.expect(t, identityStart, key, failed, 409)
	stopCheck(t, "select count(*) from app.link_challenges where delivery='unknown' and attempts=0", "1")
	for range 10 {
		start(c, "email", "login", "limited@example.invalid", "", 200)
	}
	start(c, "email", "login", "limited@example.invalid", "", 429)
	mu.Lock()
	defer mu.Unlock()
	if sent != len(proofs) {
		t.Fatal("duplicate send")
	}
}
