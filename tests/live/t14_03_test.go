package live

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"testing"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/modelcontextprotocol/go-sdk/mcp"
	"golang.org/x/oauth2"
)

// 隔离授权服务器实际发放一次性码，校验 PKCE，轮换并注销本轮合成账号。
type isolatedIssuer struct {
	config             *runtime.RemoteConfig
	profile            runtime.RemoteProfile
	mu                 sync.Mutex
	codes              map[string]url.Values
	refresh, access    map[string]string
	rotations, revoked int
	drop, dropCancel   atomic.Bool
}

func newIssuer(t *testing.T, m *mcp.Server, scopes ...string) *isolatedIssuer {
	a := &isolatedIssuer{codes: map[string]url.Values{}, access: map[string]string{}, refresh: map[string]string{}}
	endpoint := nodeServer(t, m, func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			a.mu.Lock()
			who := a.access[strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")]
			a.mu.Unlock()
			if who == "" {
				http.Error(w, "invalid", 401)
				return
			}
			r.Header.Set("X-Test-Subject", who)
			if r.Header.Get("Mcp-Method") == "tools/call" && a.drop.CompareAndSwap(true, false) || r.Header.Get("Mcp-Method") == "tasks/cancel" && a.dropCancel.CompareAndSwap(true, false) {
				// 服务端完成处理后断开真实 TCP 连接，客户端没有可用回执。
				next.ServeHTTP(httptest.NewRecorder(), r)
				conn, _, err := w.(http.Hijacker).Hijack()
				if err == nil {
					conn.Close()
				}
				return
			}
			next.ServeHTTP(w, r)
		})
	})
	srv := httptest.NewServer(a)
	t.Cleanup(srv.Close)
	a.profile = runtime.RemoteProfile{Protocol: modern, Endpoint: endpoint, Issuer: srv.URL, ClientID: "hisuda", Redirect: "https://localhost:8000/api/apps/connections", Scopes: scopes}
	a.config = &runtime.RemoteConfig{Profiles: map[string]runtime.RemoteProfile{"demo": a.profile}}
	rand.Read(a.config.Key[:])
	return a
}
func (a *isolatedIssuer) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	a.mu.Lock()
	defer a.mu.Unlock()
	p := a.profile
	deny := func() { http.Error(w, "denied", 400) }
	if r.FormValue("client_id") != p.ClientID {
		deny()
		return
	}
	switch r.URL.Path {
	case "/authorize":
		q := r.URL.Query()
		if q.Get("resource") != p.Endpoint || q.Get("redirect_uri") != p.Redirect || q.Get("code_challenge_method") != "S256" || q.Get("response_type") != "code" {
			deny()
			return
		}
		code := random()
		a.codes[code] = q
		http.Redirect(w, r, p.Redirect+"?"+url.Values{"code": {code}, "state": {q.Get("state")}, "iss": {p.Issuer}}.Encode(), 302)
	case "/revoke":
		if a.refresh[r.FormValue("token")] == "" {
			deny()
			return
		}
		delete(a.refresh, r.FormValue("token"))
		a.revoked++
	case "/token":
		var who string
		switch r.FormValue("grant_type") {
		case "authorization_code":
			code := r.FormValue("code")
			q := a.codes[code]
			delete(a.codes, code)
			if q.Get("code_challenge") != oauth2.S256ChallengeFromVerifier(r.FormValue("code_verifier")) || r.FormValue("redirect_uri") != p.Redirect || r.FormValue("resource") != p.Endpoint {
				deny()
				return
			}
			who = q.Get("login_hint")
		case "refresh_token":
			key := r.FormValue("refresh_token")
			who = a.refresh[key]
			delete(a.refresh, key)
			a.rotations++
		}
		if who == "" {
			deny()
			return
		}
		at, rt := random(), random()
		a.access[at] = who
		a.refresh[rt] = who
		scopes := strings.Join(p.Scopes, " ")
		if who == "scope" {
			scopes += " send"
		}
		if who == "mismatch" {
			who = "other"
		}
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(map[string]any{"access_token": at, "refresh_token": rt, "expires_in": 600, "token_type": "Bearer", "iss": p.Issuer, "sub": who, "aud": p.Endpoint, "scope": scopes})
	default:
		deny()
	}
}
func (a *isolatedIssuer) authorize(t *testing.T, c client, who string) map[string]any {
	t.Helper()
	start := remoteAPI(t, c, map[string]any{"op": "start", "provider": "demo", "account": who}, 200)
	cl := http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, e := cl.Get(start.URL)
	if e != nil {
		t.Fatal("authorize transport")
	}
	defer resp.Body.Close()
	if resp.StatusCode != 302 {
		t.Fatal("authorize failed")
	}
	loc, e := resp.Location()
	check(t, e)
	q := loc.Query()
	return map[string]any{"op": "callback", "issuer": q.Get("iss"), "code": q.Get("code"), "state": q.Get("state"), "provider": "demo", "redirect": a.profile.Redirect}
}
func (a *isolatedIssuer) login(t *testing.T, c client, who string) appView {
	t.Helper()
	args := a.authorize(t, c, who)
	slot := remoteAPI(t, c, args, 200)
	remoteAPI(t, c, args, 403)
	if slot.Slot == "" || slot.Account != who || slot.Revision != 1 {
		t.Fatal("wrong slot")
	}
	return slot
}
func TestT1403(t *testing.T) {
	m := testNode(modern)
	var seen sync.Map
	m.AddTool(lookupTool(40), func(_ context.Context, r *mcp.CallToolRequest) (*mcp.CallToolResult, error) {
		who := r.Extra.Header.Get("X-Test-Subject")
		if who == "reflect" {
			return remoteResult(r.Extra.Header.Get("Authorization")), nil
		}
		seen.Store(who, true)
		return remoteResult(who), nil
	})
	a := newIssuer(t, m, "lookup")
	var stopped atomic.Bool
	a.config.Stopped = stopped.Load
	c, path, bot := appClient(t, a.config)
	appGrant(t, bot, "lookup")
	t.Run("callback_fences", func(t *testing.T) {
		for _, who := range []string{"scope", "mismatch", "expired", "wrongIssuer", "redirect"} {
			args := a.authorize(t, c, who)
			switch who {
			case "expired":
				fixture(t, "update app.remote_challenges set expires_at=clock_timestamp() where consumed_at is null")
			case "wrongIssuer":
				args["issuer"] = "https://elsewhere.invalid"
			case "redirect":
				args["redirect"] = "https://elsewhere.invalid"
			}
			remoteAPI(t, c, args, 403)
		}
		if len(remoteAPI(t, c, nil, 200).Items) != 0 {
			t.Fatal("failed exchange linked")
		}
	})
	one, two := a.login(t, c, "one"), a.login(t, c, "two")
	if one.Slot == two.Slot {
		t.Fatal("same slot")
	}
	t.Run("cross_account", func(t *testing.T) {
		other := separate(t, c)
		_, b := dmSetup(t, other)
		appGrant(t, b, "lookup")
		remoteAPI(t, other, map[string]any{"op": "discover", "slot": one.Slot}, 403)
		p := map[string]any{"op": "bind", "slot": two.Slot, "bot": bot, "revision": 1, "tool": "lookup", "query": "17", "hash": remoteAPI(t, c, map[string]any{"op": "discover", "slot": one.Slot}, 200).Tools["lookup"].Hash}
		remoteAPI(t, c, p, 403)
	})
	t.Run("rotate_once", func(t *testing.T) {
		var wg sync.WaitGroup
		var good atomic.Int32
		for range 5 {
			wg.Go(func() {
				req, _ := http.NewRequest("POST", c.url+appsPath, strings.NewReader(`{"op":"refresh","slot":"`+one.Slot+`","revision":1}`))
				req.Header.Set("Origin", c.url)
				req.Header.Set("Idempotency-Key", random())
				req.Header.Set("Content-Type", "application/json")
				r, e := c.Do(req)
				if e != nil {
					t.Error("refresh transport")
					return
				}
				defer r.Body.Close()
				if r.StatusCode == 200 {
					good.Add(1)
				} else if r.StatusCode != 403 {
					t.Error("refresh status")
				}
			})
		}
		wg.Wait()
		a.mu.Lock()
		defer a.mu.Unlock()
		if good.Load() != 1 || a.rotations != 1 {
			t.Fatalf("rotations=%d successes=%d", a.rotations, good.Load())
		}
	})
	one.Revision++
	for _, slot := range []appView{one, two} {
		t.Run("worker_"+slot.Account, func(t *testing.T) {
			bindLookup(t, c, bot, slot)
			src := postText(t, c, path, workerGoal)
			waitValue(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and body='"+originalResult+"'", "1")
			if _, ok := seen.Load(slot.Account); !ok {
				t.Fatal("wrong credential")
			}
			if slot.Slot == one.Slot {
				remoteAPI(t, c, map[string]any{"op": "revoke", "slot": slot.Slot, "revision": slot.Revision}, 200)
				remoteAPI(t, c, map[string]any{"op": "discover", "slot": slot.Slot}, 403)
				a.mu.Lock()
				revoked := a.revoked
				a.mu.Unlock()
				if revoked != 1 {
					t.Fatal("revocation")
				}
				stopCheck(t, "select count(*) from app.connection_audit where slot='"+slot.Slot+"'", "5")
				stopCheck(t, "select count(*) from app.credentials where purpose='app.oauth' and state='active' and tenant_id=(select tenant_id from app.bots where id='"+bot+"')", "1")
			}
			t.Logf("slot=%s revision=%d source=%s", slot.Slot, slot.Revision, src.ID)
		})
	}
	t.Run("reflected_secret", func(t *testing.T) {
		slot := a.login(t, c, "reflect")
		bindLookup(t, c, bot, slot)
		_ = postText(t, c, path, workerGoal)
		waitValue(t, "select f.state from run.effects f join app.remote_permits p on f.id=p.effect_id where p.connection_id='"+slot.Slot+"'", "unknown")
	})
	t.Run("redirect_expiry_rollback", func(t *testing.T) {
		args := a.authorize(t, c, "temporary")
		loc := appsPath + "?" + url.Values{"code": {args["code"].(string)}, "state": {args["state"].(string)}, "iss": {a.profile.Issuer}}.Encode()
		r, e := c.Get(c.url + loc)
		if e != nil || r.StatusCode != 200 {
			t.Fatal("registered redirect")
		}
		var temp appView
		read(t, r, &temp)
		if temp.Slot == "" || temp.Account != "temporary" {
			t.Fatal("redirect did not complete")
		}
		remoteAPI(t, c, args, 403)
		fixture(t, "update app.credentials set expires_at=clock_timestamp() where id=(select credential_id from app.connections where id='"+temp.Slot+"')")
		remoteAPI(t, c, map[string]any{"op": "discover", "slot": temp.Slot}, 403)
		stopped.Store(true)
		remoteAPI(t, c, map[string]any{"op": "start", "provider": "demo", "account": "three"}, 403)
		a.mu.Lock()
		before := a.revoked
		a.mu.Unlock()
		remoteAPI(t, c, map[string]any{"op": "revoke", "slot": temp.Slot, "revision": 1}, 200)
		a.mu.Lock()
		after := a.revoked
		a.mu.Unlock()
		if after-before != 1 {
			t.Fatal("rollback revocation")
		}
		stopCheck(t, "select state,revocation_pending from app.connections where id='"+temp.Slot+"'", "revoked|f")
	})
	a.mu.Lock()
	defer a.mu.Unlock()
	for at := range a.access {
		if strings.Contains(fixture(t, "select args_ref,receipt from run.effects where root_id in(select root_id from run.tasks where owner_bot_id='"+bot+"')"), at) {
			t.Fatal("credential leak")
		}
	}
}
