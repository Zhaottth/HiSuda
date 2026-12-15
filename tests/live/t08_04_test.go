package live

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/cookiejar"
	"net/url"
	"os"
	"strings"
	"testing"
	"time"
)

const bots = "/api/bots"
const create = `{"version":1,"name":"North"}`
const challenges = "/api/auth/challenges"
const password = "/api/auth/password"

func customer(t *testing.T) client {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	c, _ := launch(t, t.TempDir(), "", "HISUDA_API_PASSWORD="+os.Getenv("HISUDA_API_PASSWORD"))
	c.expect(t, "/health", "", "", 200)
	return separate(t, c)
}
func separate(t *testing.T, c client) client {
	jar, e := cookiejar.New(nil)
	check(t, e)
	cli := *c.Client
	cli.Jar = jar
	c.Client = &cli
	return c
}
func read(t *testing.T, r *http.Response, v any) {
	t.Helper()
	defer r.Body.Close()
	check(t, json.NewDecoder(r.Body).Decode(v))
}
func (c client) form(t *testing.T, email, pass, flow string) string {
	t.Helper()
	body := fmt.Sprintf(`{"version":1,"channel":"password","purpose":"%s","email":"%s"}`, flow, email)
	var v struct{ Challenge, Delivery string }
	read(t, c.call(t, challenges, random(), body, 200), &v)
	if len(v.Challenge) != 64 || v.Delivery != "not_required" {
		t.Fatal("invalid challenge")
	}
	return fmt.Sprintf(`{"version":1,"purpose":"%s","email":"%s","password":"%s","challenge":"%s","agreement":"dev-1"}`, flow, email, pass, v.Challenge)
}
func (c client) register(t *testing.T, email, pass string) {
	t.Helper()
	body := c.form(t, email, pass, "register")
	r := c.call(t, password, random(), body, 200)
	cookies := r.Cookies()
	if len(cookies) != 1 || !cookies[0].Secure || !cookies[0].HttpOnly || cookies[0].Domain != "" || cookies[0].SameSite != http.SameSiteStrictMode {
		t.Fatal("unsafe cookie")
	}
	r.Body.Close()
	c.expect(t, password, random(), body, 401)
}

type botResult struct {
	Bot struct {
		ID, Name string
		DM       string `json:"default_dm_id"`
		Revision int
	}
}

func (c client) create(t *testing.T, key string) botResult {
	t.Helper()
	var v botResult
	read(t, c.call(t, bots, key, create, 201), &v)
	if len(v.Bot.ID) != 36 || v.Bot.Name != "North" || len(v.Bot.DM) != 36 {
		t.Fatal("invalid bot")
	}
	return v
}
func TestT0804(t *testing.T) {
	c := customer(t)
	c.expect(t, bots, "", "", 401)
	c.expect(t, challenges, random(), `{"version":1,"channel":"sms","purpose":"login","email":""}`, 503)
	c.expect(t, invoke, "a", prompt, 401)
	email, pass := random()[:24]+"@example.invalid", random()
	c.register(t, email, pass)
	c.expect(t, password, random(), c.form(t, email, random(), "register"), 409)
	wrong := c.form(t, email, random(), "login")
	c.expect(t, password, random(), wrong, 401)
	c.expect(t, password, random(), wrong, 401)
	u, e := url.Parse(c.url)
	check(t, e)
	prior := c.Jar.Cookies(u)
	c.expect(t, "/api/auth/logout", random(), `{"version":1}`, 200)
	c.Jar.SetCookies(u, prior)
	c.expect(t, bots, "", "", 401)
	form := c.form(t, email, pass, "login")
	c.expect(t, password, random(), strings.Replace(form, "login", "register", 1), 401)
	c.expect(t, password, random(), strings.Replace(form, email, "wrong@example.invalid", 1), 401)
	start := time.Now()
	c.expect(t, password, random(), form, 200)
	t.Log("password login", time.Since(start))
	c.expect(t, password, random(), form, 401)
	c.expect(t, bots, random(), `{"version":1,"name":"x","tenant_id":"spoof"}`, 422)
	req, e := http.NewRequest("POST", c.url+bots, strings.NewReader(create))
	check(t, e)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Idempotency-Key", random())
	req.Header.Set("Origin", "https://example.invalid")
	res, e := c.Do(req)
	check(t, e)
	res.Body.Close()
	if res.StatusCode != 403 {
		t.Fatal("cross-origin")
	}
	key := random()
	var a, b botResult
	t.Run("same_key", func(t *testing.T) {
		t.Run("first", func(t *testing.T) { t.Parallel(); a = c.create(t, key) })
		t.Run("second", func(t *testing.T) { t.Parallel(); b = c.create(t, key) })
	})
	if a != b {
		t.Fatal("duplicate")
	}
	c.expect(t, bots, key, strings.Replace(create, "North", "South", 1), 409)
	c.expect(t, bots+"/"+a.Bot.ID, "", "", 200)
	other := separate(t, c)
	other.register(t, random()[:24]+"@example.invalid", random())
	other.expect(t, bots+"/"+a.Bot.ID, "", "", 404)
	if other.create(t, key) == a {
		t.Fatal("tenant crossover")
	}
	if fixture(t, `select count(*)=2 and count(distinct s.id)=2 and count(distinct b.default_dm_id)=2
 and bool_and((select count(*) from app.room_members m where m.room_id=b.default_dm_id)=2)
 and (select count(*) from app.request_receipts)=2 and not exists(select from run.runs)
 and not exists(select from app.credentials) and not exists(select from run.effects)
 from app.bots b join run.sessions s on b.main_session_id=s.id and s.kind='main'
 join app.users u on b.owner_user_id=u.id and u.password_hash like '$argon2id$%'`) != "t" {
		t.Fatal("main or DM invariant")
	}
	fixture(t, "update app.grants set revoked_at=clock_timestamp(),revision=revision+1")
	c.expect(t, bots, key, create, 403)
	c.expect(t, bots, "", "", 403)
}
