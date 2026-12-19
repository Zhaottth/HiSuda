package server

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"io"
	"log/slog"
	"math"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/google/jsonschema-go/jsonschema"
	"github.com/modelcontextprotocol/go-sdk/jsonrpc"
	"github.com/modelcontextprotocol/go-sdk/mcp"
	"golang.org/x/oauth2"
)

type SourceEvidence struct {
	Effect   string    `json:"effect"`
	URL      string    `json:"url"`
	Accessed time.Time `json:"accessed"`
	SHA256   string    `json:"sha256"`
	Result   string    `json:"result"`
	License  string    `json:"license"`
}

var errSource = errors.New("source_unavailable")
var errScope = errors.New("source_not_authorized")
var routePath = regexp.MustCompile(`^/route/v1/driving/(-?[0-9]{1,3}\.[0-9]{1,6},-?[0-9]{1,2}\.[0-9]{1,6});(-?[0-9]{1,3}\.[0-9]{1,6},-?[0-9]{1,2}\.[0-9]{1,6})$`)
var placePath = regexp.MustCompile(`^/wiki/[A-Za-z_-]{1,80}$`)
var paperPath = regexp.MustCompile(`^/papers/w[0-9]{1,8}$`)

// 服务端只接只读公开端点，禁止任意 URL、重定向、凭据和供应商写入口。
func PublicSource(kind, raw string) bool {
	u, e := url.Parse(raw)
	if e != nil || len(raw) > 512 || u.Scheme != "https" || u.User != nil || u.Fragment != "" || u.RawPath != "" || u.ForceQuery {
		return false
	}
	switch kind {
	case "page":
		return u.RawQuery == "" && (u.Host == "www.nber.org" && paperPath.MatchString(u.Path) || u.Host == "www.gsb.stanford.edu" && strings.HasPrefix(u.Path, "/faculty-research/working-papers/") && placePath.MatchString("/wiki/"+strings.TrimPrefix(u.Path, "/faculty-research/working-papers/")))
	case "travel":
		return u.Host == "en.wikivoyage.org" && placePath.MatchString(u.Path) && u.RawQuery == ""
	case "route":
		return u.Host == "router.project-osrm.org" && routePath.MatchString(u.Path) && u.RawQuery == "overview=false"
	case "search":
		q := u.Query()
		title := q.Get("query.title")
		return u.Host == "api.crossref.org" && u.Path == "/works" && title != "" && len(title) <= 128 && u.RawQuery == "query.title="+url.QueryEscape(title)+"&rows=3"
	}
	return false
}

type SourceRead struct {
	spec        runtime.ToolSpec
	url, effect string
	expires     time.Time
	current     func(context.Context) bool
	mu          sync.Mutex
	sent        bool
	proof       SourceEvidence
}

// 仅供获准的单次工作调用。未绑定持久 Effect 消费者前不挂用户入口。
func NewSourceRead(purpose, kind, raw, effect string, expires time.Time, current func(context.Context) bool) (*SourceRead, error) {
	spec, ok := runtime.WorkSpec(purpose, kind)
	if !ok || !PublicSource(kind, raw) || current == nil || effect == "" || !time.Now().Before(expires) {
		return nil, errScope
	}
	return &SourceRead{spec: spec, url: raw, effect: effect, expires: expires, current: current}, nil
}

func dialSource(ctx context.Context, _, addr string) (net.Conn, error) {
	host, port, e := net.SplitHostPort(addr)
	if e != nil || port != "443" {
		return nil, errScope
	}
	ips, e := net.DefaultResolver.LookupNetIP(ctx, "ip4", host)
	if e != nil || len(ips) == 0 {
		return nil, errSource
	}
	// 钉住已检地址，拒绝本地、共享、保留及测试网段。
	for _, ip := range ips {
		if !ip.Is4() || !ip.IsGlobalUnicast() || ip.IsPrivate() || ip.As4()[0] == 0 || ip.As4()[0] >= 224 {
			return nil, errScope
		}
		for _, prefix := range []string{"100.64.0.0/10", "192.0.0.0/24", "192.0.2.0/24", "192.88.99.0/24", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24"} {
			if netip.MustParsePrefix(prefix).Contains(ip) {
				return nil, errScope
			}
		}
	}
	return (&net.Dialer{}).DialContext(ctx, "tcp4", net.JoinHostPort(ips[0].String(), port))
}

func (r *SourceRead) Read(ctx context.Context) (SourceEvidence, error) {
	return r.read(ctx, nil)
}

// 只允许开发机明确指定的无身份回环 CONNECT 出口。TLS 仍核验原站域名。
func (r *SourceRead) ReadViaLoopback(ctx context.Context, port uint16) (SourceEvidence, error) {
	if port == 0 {
		return SourceEvidence{}, errScope
	}
	return r.read(ctx, &url.URL{Scheme: "http", Host: fmt.Sprintf("127.0.0.1:%d", port)})
}
func (r *SourceRead) read(ctx context.Context, proxy *url.URL) (SourceEvidence, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	var empty SourceEvidence
	valid := func() bool { return ctx.Err() == nil && time.Now().Before(r.expires) && r.current(ctx) }
	if !valid() {
		return empty, errScope
	}
	if r.sent {
		if r.proof.SHA256 == "" {
			return empty, errors.New("read_unconfirmed")
		}
		return r.proof, nil
	}
	ctx, cancel := context.WithDeadline(ctx, r.expires)
	defer cancel()
	transport := &http.Transport{DialContext: dialSource, DisableKeepAlives: true, MaxResponseHeaderBytes: 32768, TLSHandshakeTimeout: 6 * time.Second}
	if proxy != nil {
		transport.Proxy = http.ProxyURL(proxy)
		transport.DialContext = (&net.Dialer{}).DialContext
	}
	client := http.Client{Timeout: r.spec.Timeout, Transport: transport, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	req, e := http.NewRequestWithContext(ctx, http.MethodGet, r.url, nil)
	if e != nil {
		return empty, errSource
	}
	req.Header.Set("User-Agent", "HiSuda-Development/2 (read-only source verification)")
	r.sent = true
	res, e := client.Do(req)
	if e != nil {
		return empty, errSource
	}
	defer res.Body.Close()
	if res.StatusCode != 200 {
		return empty, fmt.Errorf("source_http_%d", res.StatusCode)
	}
	const limit = 2 << 20
	data, e := io.ReadAll(io.LimitReader(res.Body, limit+1))
	if e != nil || len(data) > limit {
		return empty, errSource
	}
	result, license := extractSource(r.spec.Name, data)
	if result == "" || len(result) > 8192 {
		return empty, errSource
	}
	if !valid() {
		return empty, errScope
	}
	r.proof = SourceEvidence{r.effect, r.url, time.Now().UTC(), fmt.Sprintf("%x", sha256.Sum256(data)), result, license}
	return r.proof, nil
}

var sourceDescription = regexp.MustCompile(`(?is)<meta\s+name="description"\s+content="([^"]{1,1000})"`)
var sourceTitle = regexp.MustCompile(`(?is)<title[^>]*>([^<]{1,512})</title>`)

func extractSource(kind string, data []byte) (string, string) {
	switch kind {
	case "page", "travel":
		if m := sourceTitle.FindSubmatch(data); m != nil {
			s := strings.TrimSpace(html.UnescapeString(string(m[1])))
			if kind == "page" && (strings.Contains(s, "NBER") || strings.HasSuffix(s, ": Working Paper")) || kind == "travel" && strings.Contains(s, "Wikivoyage") {
				if m := sourceDescription.FindSubmatch(data); m != nil {
					words := strings.Fields(html.UnescapeString(string(m[1])))
					s += " — " + strings.Join(words[:min(18, len(words))], " ")
				}
				return s, "public metadata only; reuse rights not verified"
			}
		}
	case "search":
		var resp struct {
			Message struct {
				Items []struct {
					DOI       string
					Title     []string
					Published struct {
						Date [][]int `json:"date-parts"`
					}
				}
			}
		}
		if json.Unmarshal(data, &resp) == nil && len(resp.Message.Items) > 0 && len(resp.Message.Items) <= 3 {
			for _, v := range resp.Message.Items {
				if v.DOI == "" || len(v.Title) == 0 {
					return "", ""
				}
			}
			b, _ := json.Marshal(resp.Message.Items)
			return string(b), "Crossref bibliographic metadata"
		}
	case "route":
		var resp struct {
			Code   string
			Routes []struct{ Distance, Duration float64 }
		}
		if json.Unmarshal(data, &resp) == nil && resp.Code == "Ok" && len(resp.Routes) > 0 && resp.Routes[0].Distance > 0 && resp.Routes[0].Duration > 0 {
			return fmt.Sprintf("driving %.1f m, %.1f s (estimate)", resp.Routes[0].Distance, resp.Routes[0].Duration), "OSRM, © OpenStreetMap contributors, ODbL"
		}
	}
	return "", ""
}

type Close struct {
	Day    string
	Points int64
}
type Market struct {
	Index        string
	AsOf         time.Time
	DelayMinutes int
	Closes       []Close
}

// 交易日来自受信日历，不按自然日补行。固定点数，区间变化四舍五入为基点。
func (m Market) ChangeBP(calendar []string) (int64, error) {
	if len(calendar) != 5 || len(m.Closes) != 5 || m.Index == "" || m.AsOf.IsZero() || m.DelayMinutes < 0 || m.DelayMinutes > 1440 {
		return 0, errSource
	}
	for i, c := range m.Closes {
		d, e := time.Parse("2006-01-02", c.Day)
		if e != nil || c.Day != calendar[i] || i > 0 && c.Day <= calendar[i-1] || d.Add(7*time.Hour+time.Duration(m.DelayMinutes)*time.Minute).After(m.AsOf) || c.Points <= 0 || c.Points > 1e12 {
			return 0, errSource
		}
	}
	a := m.Closes[0].Points
	delta := (m.Closes[4].Points - a) * 10000
	if delta < 0 {
		return (delta - a/2) / a, nil
	}
	return (delta + a/2) / a, nil
}

type Quote struct {
	Item, Spec, Vendor, Currency, Terms string
	Fen, Count                          int64
	At, Until                           time.Time
}

func TotalFen(items []Quote, now time.Time) (int64, error) {
	if len(items) == 0 {
		return 0, errSource
	}
	var sum int64
	for _, q := range items {
		if q.Currency != "CNY" || q.Item == "" || q.Spec == "" || q.Vendor == "" || q.Terms == "" || q.At.IsZero() || q.At.After(now) || !now.Before(q.Until) || q.Fen <= 0 || q.Count <= 0 || q.Fen > (math.MaxInt64-sum)/q.Count {
			return 0, errSource
		}
		sum += q.Fen * q.Count
	}
	return sum, nil
}

// 配置来自服务端的隔离档案，远端自述、客户端和模型均不能指定端点或风险等级。
type appInput struct {
	Draft, Recipient, Body, File, SHA          string
	Version                                    int64
	Op, Provider, Slot, Bot, Tool, Hash, Query string
	Effect, Nonce, Answer                      string
	State, Code, Issuer, Redirect, Account     string
	Revision                                   int64
}
type remoteSlot struct {
	Slot, Tenant, Provider, Endpoint, Protocol, Account, State string
	Revision                                                   int64
	Scopes                                                     []string
	Tool, Hash, Operation                                      string
	Args                                                       map[string]string
}
type remoteTool struct {
	Name          string `json:"name"`
	Hash          string `json:"hash"`
	input, output *jsonschema.Resolved
}
type remoteCatalog struct {
	Tools    map[string]remoteTool `json:"tools"`
	Pages    int                   `json:"pages"`
	Protocol string                `json:"protocol"`
}
type remoteSession struct {
	wire *remoteHTTP
	*mcp.ClientSession
	tools map[string]remoteTool
	pages int
}

func (c *customers) stopped() bool {
	return c.remote == nil || c.remote.Stopped != nil && c.remote.Stopped()
}

func localEndpoint(raw string) bool {
	u, e := url.Parse(raw)
	return e == nil && u.Scheme == "http" && u.Hostname() == "127.0.0.1" && u.Port() != "" && u.User == nil && u.RawQuery == "" && u.Fragment == "" && u.RawPath == ""
}
func (c *customers) profile(s remoteSlot) (runtime.RemoteProfile, error) {
	p, ok := c.remote.Profiles[s.Provider]
	if ok && p.Protocol != "2026-07-28" && p.Protocol != "2025-11-25" {
		return p, errMCPVersion
	}
	if !ok || !localEndpoint(p.Endpoint) ||
		s.Slot != "" && (p.Endpoint != s.Endpoint || p.Protocol != s.Protocol) {
		return p, errScope
	}
	return p, nil
}

// 授权回跳从固定注册档案取得 provider，禁止重复参数、开放跳转和跨档案混用。
func (c *customers) appRedirect(r *http.Request, dst *appInput) bool {
	if c == nil || c.remote == nil || r.Method != "GET" || r.URL.Path != "/api/apps/connections" || len(r.URL.RawQuery) > 2048 {
		return false
	}
	q, e := url.ParseQuery(r.URL.RawQuery)
	if e != nil || len(q) != 3 || len(q["iss"]) != 1 || len(q["code"]) != 1 || len(q["state"]) != 1 || len(q.Get("state")) != 64 {
		return false
	}
	var p appInput
	for name, profile := range c.remote.Profiles {
		if profile.Issuer == "" || q.Get("iss") != profile.Issuer {
			continue
		}
		if p.Provider != "" {
			return false
		}
		p = appInput{Op: "callback", Provider: name, Issuer: profile.Issuer, Redirect: profile.Redirect, Code: q.Get("code"), State: q.Get("state")}
	}
	if dst != nil {
		*dst = p
	}
	return p.Provider != ""
}

// 探测只协商并重新列目录，不在用户 API 内执行工作工具。
func (c *customers) appCatalog(w http.ResponseWriter, r *http.Request, tok []byte, slot, method string) {
	if c.remote == nil {
		reject(w, 503, "apps_unconfigured")
		return
	}
	var probe struct{ Tool, Hash string }
	if method == "tools" && r.Method != "GET" || method == "test" && r.Method != "POST" {
		reject(w, 405, "invalid_method")
		return
	}
	if method == "test" && !decode(w, r, &probe, "tool", "hash") {
		return
	}
	raw, e := c.appAction(r.Context(), tok, appInput{Op: "discover", Slot: slot}, "")
	if e != nil {
		rejectApp(w, e)
		return
	}
	if method == "test" {
		catalog, valid := raw.(remoteCatalog)
		if !valid {
			rejectApp(w, errScope)
			return
		}
		tool, ok := catalog.Tools[probe.Tool]
		if !ok || tool.Hash != probe.Hash {
			reject(w, 403, "app_not_authorized")
			return
		}
		reply(w, 200, tool)
		return
	}
	reply(w, 200, raw)
}

var errMCPVersion = errors.New("mcp_unsupported_protocol")
var errMCPNegotiation = errors.New("mcp_negotiation_failed")

func rejectApp(w http.ResponseWriter, err error) {
	if errors.Is(err, errMCPVersion) || errors.Is(err, errMCPNegotiation) {
		reply(w, 422, map[string]any{"error": map[string]any{"code": err.Error(), "message": http.StatusText(422), "retryable": false, "request_id": w.Header().Get("X-Request-ID"), "supported": []string{"2026-07-28", "2025-11-25"}}})
		return
	}
	reject(w, 403, "app_not_authorized")
}

func (c *customers) apps(w http.ResponseWriter, r *http.Request, tok []byte) {
	if c.remote == nil {
		reject(w, 503, "apps_unconfigured")
		return
	}
	var p appInput
	if r.Method == "GET" {
		p.Op = "list"
		if r.URL.RawQuery != "" {
			w.Header().Set("Referrer-Policy", "no-referrer")
			if !c.appRedirect(r, &p) {
				reject(w, 403, "invalid_callback")
				return
			}
		}
	} else if r.Method != "POST" && r.Method != "DELETE" {
		reject(w, 405, "invalid_method")
		return
	} else if !decode(w, r, &p, "op", "provider?", "slot?", "bot?", "tool?", "hash?", "query?", "revision?", "state?", "code?", "issuer?", "redirect?", "account?", "effect?", "nonce?", "answer?", "draft?", "version?", "recipient?", "body?", "file?", "sha?") {
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 10*time.Second)
	defer cancel()
	if r.Method == "DELETE" && p.Op != "revoke" {
		reject(w, 403, "invalid_method")
		return
	}
	out, err := c.appAction(ctx, tok, p, r.Header.Get("Idempotency-Key"))
	if err != nil {
		rejectApp(w, err)
		return
	}
	reply(w, 200, out)
}
func (c *customers) appAction(ctx context.Context, tok []byte, p appInput, key string) (any, error) {
	params := map[string]any{"slot": p.Slot, "key": key, "bot": p.Bot, "revision": p.Revision, "provider": p.Provider}
	action := func(op string) (json.RawMessage, error) {
		var out json.RawMessage
		e := c.db.QueryRow(ctx, "select app.remote_access($1,$2,$3)", tok, op, params).Scan(&out)
		return out, e
	}
	switch p.Op {
	case "card", "answer":
		if p.Op == "card" && p.Answer != "" || p.Op == "answer" && (c.stopped() || !slices.Contains([]string{"short", "long", "accept", "decline", "cancel"}, p.Answer)) {
			return nil, errScope
		}
		var out json.RawMessage
		e := c.db.QueryRow(ctx, "select app.remote_card($1,$2,$3,$4)", tok, p.Effect, p.Nonce, p.Answer).Scan(&out)
		return out, e
	case "start", "callback", "refresh", "revoke":
		return c.oauth(ctx, tok, p)
	case "draft", "approve", "review", "status", "verify":
		return c.outbound(ctx, tok, p, key)
	case "list":
		var out json.RawMessage
		e := c.db.QueryRow(ctx, "select app.remote_index($1)", tok).Scan(&out)
		return out, e
	}
	if c.stopped() {
		return nil, errScope
	}
	if p.Op == "connect" {
		profile, e := c.profile(remoteSlot{Provider: p.Provider})
		if e != nil {
			return nil, e
		}
		if profile.Issuer != "" {
			return nil, errScope
		}
		params["endpoint"], params["protocol"] = profile.Endpoint, profile.Protocol
		return action("connect")
	}
	if p.Op != "discover" && p.Op != "bind" {
		return nil, errScope
	}
	raw, e := action("get")
	var slot remoteSlot
	if e != nil || json.Unmarshal(raw, &slot) != nil {
		return nil, errScope
	}
	sess, e := c.discover(ctx, slot)
	if e != nil {
		return nil, e
	}
	defer sess.Close()
	if p.Op == "discover" {
		return remoteCatalog{sess.tools, sess.pages, slot.Protocol}, nil
	}
	t, ok := sess.tools[p.Tool]
	args := map[string]string{"query": p.Query}
	if p.Op != "bind" || !appRead(p.Tool) || !ok || p.Hash != t.Hash || !validSkillText(p.Query, 256) || !validRemote(t.input, args) {
		return nil, errScope
	}
	params["tool"], params["hash"], params["args"] = t.Name, t.Hash, args
	return action("bind")
}

type remoteHTTP struct {
	sent             atomic.Bool
	task             atomic.Pointer[remoteTask]
	handle           string
	endpoint, bearer string
	base             *http.Transport
}
type limitedBody struct {
	io.Reader
	io.Closer
}

func (t *remoteHTTP) RoundTrip(req *http.Request) (*http.Response, error) {
	if req.URL.String() != t.endpoint {
		return nil, errScope
	}
	r := req.Clone(req.Context())
	// 即使 SDK 内部重列，第二个业务请求也不能离开进程。
	if r.Header.Get("Mcp-Method") == "tools/call" && t.sent.Swap(true) {
		return nil, errScope
	}
	if strings.HasPrefix(r.Header.Get("Mcp-Method"), "tasks/") {
		r.Header.Set("Mcp-Name", t.handle)
	}
	if t.bearer != "" {
		r.Header.Set("Authorization", "Bearer "+t.bearer)
	}
	resp, e := t.base.RoundTrip(r)
	if e != nil {
		return nil, errSource
	}
	resp.Body = limitedBody{io.LimitReader(resp.Body, 256<<10), resp.Body}
	// SDK 未导出 CreateTaskResult。在已协商 JSON 响应中只取扩展判别字段，原报文仍交 SDK 解析。
	if r.Header.Get("Mcp-Method") == "tools/call" && strings.HasPrefix(resp.Header.Get("Content-Type"), "application/json") {
		b, err := io.ReadAll(resp.Body)
		resp.Body.Close()
		if err != nil {
			return nil, errSource
		}
		resp.Body = io.NopCloser(bytes.NewReader(b))
		var frame struct{ Result remoteTask }
		if json.Unmarshal(b, &frame) == nil && frame.Result.ResultType == "task" {
			t.task.Store(&frame.Result)
		}
	}
	return resp, nil
}
func remoteSchema(v any) (*jsonschema.Resolved, error) {
	b, e := json.Marshal(v)
	var s jsonschema.Schema
	if e != nil || len(b) > 8192 || json.Unmarshal(b, &s) != nil || s.Type != "object" || strings.Contains(string(b), "x-mcp-header") {
		return nil, errScope
	}
	return s.Resolve(&jsonschema.ResolveOptions{Loader: func(*url.URL) (*jsonschema.Schema, error) { return nil, errScope }})
}
func validRemote(schema *jsonschema.Resolved, v any) bool {
	b, e := json.Marshal(v)
	var data any
	return e == nil && len(b) <= 8192 && json.Unmarshal(b, &data) == nil && schema.Validate(data) == nil
}
func (c *customers) discover(ctx context.Context, s remoteSlot) (*remoteSession, error) {
	profile, e := c.profile(s)
	if e != nil {
		return nil, e
	}
	var bearer string
	if profile.Issuer != "" {
		credential, e := c.credential(ctx, s, profile, "call")
		if e != nil || !credential.Valid() {
			return nil, errScope
		}
		bearer = credential.AccessToken
	} else if s.Account != "public" {
		return nil, errScope
	}
	transport := &remoteHTTP{endpoint: profile.Endpoint, bearer: bearer, base: &http.Transport{DisableKeepAlives: true, MaxResponseHeaderBytes: 16384}}
	httpClient := &http.Client{Transport: transport, Timeout: 12 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return errScope }}
	return connectMCP(ctx, s, transport, &mcp.StreamableClientTransport{Endpoint: profile.Endpoint, HTTPClient: httpClient, MaxRetries: -1, DisableStandaloneSSE: true, MaxEventSize: 128 << 10})
}

// HTTP 和 Box 标准流共享唯一官方客户端、分页、版本、schema 和单次派发限制。
func connectMCP(ctx context.Context, s remoteSlot, transport *remoteHTTP, wire mcp.Transport) (*remoteSession, error) {
	opts := &mcp.ClientOptions{Logger: slog.New(slog.DiscardHandler), Capabilities: &mcp.ClientCapabilities{}, MultiRoundTrip: &mcp.MultiRoundTripOptions{Disabled: true}}
	if s.Protocol == "2026-07-28" {
		opts.Capabilities.AddExtension(tasksExt, nil)
		opts.Capabilities.Elicitation = &mcp.ElicitationCapabilities{Form: &mcp.FormElicitationCapabilities{}, URL: &mcp.URLElicitationCapabilities{}}
	}
	cli := mcp.NewClient(&mcp.Implementation{Name: "hisuda", Version: "2"}, opts)
	// 禁止 SDK 在 header 变化时自行第二次调用。重列目录也要重新批准。
	for _, method := range []string{"tasks/get", "tasks/cancel", "tasks/update"} {
		if mcp.AddSendingCustomMethod[*remoteTaskParams, *remoteTask](cli, method) != nil {
			return nil, errScope
		}
	}
	var sent atomic.Bool
	cli.AddSendingMiddleware(func(next mcp.MethodHandler) mcp.MethodHandler {
		return func(ctx context.Context, method string, req mcp.Request) (mcp.Result, error) {
			if method == "tools/call" && sent.Swap(true) {
				return nil, errScope
			}
			return next(ctx, method, req)
		}
	})
	cs, e := cli.Connect(ctx, wire, &mcp.ClientSessionOptions{ProtocolVersion: s.Protocol})
	if e != nil {
		return nil, errMCPNegotiation
	}
	success := false
	defer func() {
		if !success {
			cs.Close()
		}
	}()
	info := cs.InitializeResult()
	if info == nil || info.ProtocolVersion != s.Protocol || info.ServerInfo == nil || info.Capabilities == nil || info.Capabilities.Tools == nil {
		return nil, errScope
	}
	session := &remoteSession{ClientSession: cs, wire: transport, tools: map[string]remoteTool{}}
	seen, names := map[string]bool{}, map[string]bool{}
	total := 0
	for cursor := ""; ; {
		if seen[cursor] || len(seen) >= 16 || len(cursor) > 1024 {
			return nil, errScope
		}
		seen[cursor] = true
		page, e := cs.ListTools(ctx, &mcp.ListToolsParams{Cursor: cursor})
		if e != nil || page == nil {
			return nil, errSource
		}
		b, _ := json.Marshal(page)
		total += len(b)
		if total > 128<<10 || len(names)+len(page.Tools) > 128 {
			return nil, errScope
		}
		for _, tool := range page.Tools {
			if tool == nil || names[tool.Name] {
				return nil, errScope
			}
			names[tool.Name] = true
			if !slices.Contains(s.Scopes, tool.Name) || !appRead(tool.Name) && !appWrite(tool.Name) && tool.Name != "receipt" {
				continue
			}
			in, e := remoteSchema(tool.InputSchema)
			if e != nil {
				return nil, errScope
			}
			out, e := remoteSchema(tool.OutputSchema)
			if e != nil {
				return nil, errScope
			}
			pin, _ := json.Marshal([]any{s.Slot, s.Revision, s.Protocol, info.ServerInfo, info.Capabilities, tool.Name, tool.InputSchema, tool.OutputSchema})
			session.tools[tool.Name] = remoteTool{tool.Name, fmt.Sprintf("%x", sha256.Sum256(pin)), in, out}
		}
		if page.NextCursor == "" {
			break
		}
		cursor = page.NextCursor
	}
	session.pages = len(seen)
	success = true
	return session, nil
}

// 初次执行和续接共用取消检查，Stop 或撤权中断在途请求，不打断后续只读查证。
func watchRemote(ctx context.Context, allowed func(context.Context) bool) (context.Context, context.CancelFunc) {
	ctx, cancel := context.WithCancel(ctx)

	go func() {
		tick := time.NewTicker(100 * time.Millisecond)
		defer tick.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-tick.C:
				if !allowed(ctx) {
					cancel()
					return
				}
			}
		}
	}()
	return ctx, cancel
}

func (c *customers) readSource(ctx context.Context, kind, target, effect string, until time.Time, current func(context.Context) bool) (json.RawMessage, error) {
	if kind == "skill" {
		var ref packageRef
		if json.Unmarshal([]byte(target), &ref) != nil || !current(ctx) {
			return nil, errScope
		}
		if _, ok := c.packageBytes(ctx, ref); !ok {
			return nil, errSource
		}
		return nil, nil
	}
	if kind != "mcp" && kind != "mcp_write" {
		return readChildPage(ctx, kind, target, effect, until, current)
	}
	var s remoteSlot
	permit := func(ctx context.Context, claim bool) bool {
		var slot remoteSlot
		if c.stopped() || !current(ctx) || c.db.QueryRow(ctx, "select app.remote_open($1,$2)", effect, claim).Scan(&slot) != nil {
			return false
		}
		if claim {
			s = slot
		}
		return slot.Slot == s.Slot && slot.Revision == s.Revision && slot.Hash == s.Hash
	}
	if !permit(ctx, true) {
		return nil, errScope
	}
	session, e := c.discover(ctx, s)
	if e != nil {
		return nil, e
	}
	defer session.Close()
	tool, ok := session.tools[s.Tool]
	if !ok || tool.Hash != s.Hash || appWrite(s.Tool) != (kind == "mcp_write") {
		return nil, errScope
	}
	if kind == "mcp_write" {
		if err := c.attachRemote(s.Args); err != nil {
			return nil, errScope
		}
	}
	if !validRemote(tool.input, s.Args) || !permit(ctx, false) {
		return nil, errScope
	}
	// 取消来自原任务与当前授权，远端文本没有控制权。
	ctx, cancel := watchRemote(ctx, func(ctx context.Context) bool { return permit(ctx, false) })
	defer cancel()
	result, e := session.CallTool(ctx, &mcp.CallToolParams{Name: s.Tool, Arguments: s.Args, Meta: mcp.Meta{"hisuda.dev/operation": s.Operation}})
	var wire *jsonrpc.Error
	if errors.As(e, &wire) {
		return nil, errors.New("mcp_rpc_error")
	}
	if e != nil || result == nil || !permit(ctx, false) {
		return nil, errors.New("remote_outcome_unknown")
	}
	if result.IsError || session.reflected(result) {
		return nil, errors.New("mcp_tool_error")
	}
	if kind == "mcp_write" {
		if session.wire.task.Load() != nil || result.NeedsInput() || !confirmedWrite(result, s.Operation, s.Tool, s.Args["digest"], s.Args["recipient"]) {
			return nil, errors.New("unverified_write")
		}
	}
	if session.wire.task.Load() != nil || result.NeedsInput() {
		return nil, c.parkRemote(ctx, session, s, effect, result)
	}
	return remoteProof(tool, result, effect, target)
}
func remoteProof(tool remoteTool, result *mcp.CallToolResult, effect, target string) (json.RawMessage, error) {
	if result == nil || result.IsError || !validRemote(tool.output, result.StructuredContent) {
		return nil, errors.New("mcp_invalid_output")
	}
	b, _ := json.Marshal(result.StructuredContent)
	return json.Marshal(SourceEvidence{Effect: effect, URL: target, Accessed: time.Now(), SHA256: fmt.Sprintf("%x", sha256.Sum256(b)), Result: string(b), License: "authorized_remote"})
}

func appAAD(s remoteSlot, p runtime.RemoteProfile) []byte {
	b, _ := json.Marshal([]any{"app.oauth", 1, s.Tenant, s.Slot, s.Account, s.Provider, s.Revision, p})
	return b
}
func (c *customers) credential(ctx context.Context, s remoteSlot, p runtime.RemoteProfile, mode string) (*oauth2.Token, error) {
	var v envelope
	if c.db.QueryRow(ctx, "select app.remote_secret($1,$2,$3)", s.Slot, s.Revision, mode).Scan(&v) != nil {
		return nil, errScope
	}
	plain, e := c.openRemote(appAAD(s, p), v)
	defer clear(plain)
	var t oauth2.Token
	if e != nil || json.Unmarshal(plain, &t) != nil {
		return nil, errScope
	}
	return &t, nil
}

// 固定注册档案及兑换方式，拒绝自动探测、重定向、跨用途或跨账号兑换。
func (c *customers) oauth(ctx context.Context, tok []byte, r appInput) (any, error) {
	if c.stopped() && r.Op != "revoke" {
		return nil, errScope
	}
	var slot remoteSlot
	if r.Op == "refresh" || r.Op == "revoke" {
		params := map[string]any{"slot": r.Slot}
		if c.db.QueryRow(ctx, "select app.remote_access($1,'get',$2)", tok, params).Scan(&slot) != nil || slot.Revision != r.Revision {
			return nil, errScope
		}
		if slot.Account == "public" && r.Op == "revoke" {
			var result json.RawMessage
			e := c.db.QueryRow(ctx, "select app.remote_access($1,'revoke',$2)", tok, params).Scan(&result)
			return result, e
		}
	} else {
		slot.Provider = r.Provider
	}
	p, e := c.profile(slot)
	if e != nil || !localEndpoint(p.Issuer) || p.Redirect != "https://localhost:8000/api/apps/connections" || p.ClientID == "" || len(p.Scopes) == 0 {
		return nil, errScope
	}
	cfg := oauth2.Config{ClientID: p.ClientID, RedirectURL: p.Redirect, Scopes: p.Scopes, Endpoint: oauth2.Endpoint{AuthURL: p.Issuer + "/authorize", TokenURL: p.Issuer + "/token", AuthStyle: oauth2.AuthStyleInParams}}
	client := &http.Client{Transport: &http.Transport{DisableKeepAlives: true}, Timeout: 5 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return errScope }}
	ctx = context.WithValue(ctx, oauth2.HTTPClient, client)
	profile, _ := json.Marshal(p)
	data := map[string]any{"config": fmt.Sprintf("%x", sha256.Sum256(profile)), "state": r.State, "account": r.Account, "slot": r.Slot, "revision": r.Revision,
		"provider": slot.Provider, "endpoint": p.Endpoint, "protocol": p.Protocol, "issuer": p.Issuer, "scopes": p.Scopes}
	step := func(op string) (json.RawMessage, error) {
		var out json.RawMessage
		err := c.db.QueryRow(ctx, "select app.oauth_step($1,$2,$3)", tok, op, data).Scan(&out)
		return out, err
	}
	var token *oauth2.Token
	mode := "store"
	switch r.Op {
	case "start":
		if !keyPattern.MatchString(r.Account) || r.Account == "public" {
			return nil, errScope
		}
		verifier, state := oauth2.GenerateVerifier(), nonce()+nonce()
		sealed, e := c.packRemote("pkce/"+state, verifier)
		if e != nil {
			return nil, errScope
		}
		data["state"], data["sealed"] = state, sealed
		if _, e = step("start"); e != nil {
			return nil, errScope
		}
		return map[string]string{"url": cfg.AuthCodeURL(state, oauth2.S256ChallengeOption(verifier), oauth2.SetAuthURLParam("resource", p.Endpoint), oauth2.SetAuthURLParam("login_hint", r.Account))}, nil
	case "callback":
		if len(r.State) != 64 || r.Issuer != p.Issuer || r.Redirect != p.Redirect || !validSkillText(r.Code, 512) {
			return nil, errScope
		}
		raw, e := step("consume")
		var challenge struct{ Slot, Tenant, Account, Sealed string }
		if e != nil || json.Unmarshal(raw, &challenge) != nil {
			return nil, errScope
		}
		verifier, e := c.unpackRemote("pkce/"+r.State, challenge.Sealed)
		if e != nil {
			return nil, errScope
		}
		slot.Slot, slot.Tenant, slot.Account, slot.Revision = challenge.Slot, challenge.Tenant, challenge.Account, 1
		token, e = cfg.Exchange(ctx, r.Code, oauth2.VerifierOption(verifier), oauth2.SetAuthURLParam("resource", p.Endpoint))
		if e != nil {
			return nil, errScope
		}
	case "refresh":
		// 先持久占用旧版本。中断保持待核，不能重复消费旧刷新令牌。
		if _, e = step("reserve"); e != nil {
			return nil, errScope
		}
		prev, e := c.credential(ctx, slot, p, "rotate")
		if e != nil {
			return nil, errScope
		}
		token, e = cfg.TokenSource(ctx, &oauth2.Token{RefreshToken: prev.RefreshToken}).Token()
		if e != nil || token.RefreshToken == prev.RefreshToken {
			return nil, errScope
		}
		slot.Revision++
		mode = "rotate"
	case "revoke":
		raw, e := step("revoke")
		if e != nil {
			return nil, errScope
		}
		old, e := c.credential(ctx, slot, p, "revoke")
		if e == nil {
			resp, e := client.PostForm(p.Issuer+"/revoke", url.Values{"token": {old.RefreshToken}, "client_id": {p.ClientID}, "token_type_hint": {"refresh_token"}})
			if e == nil {
				resp.Body.Close()
				if resp.StatusCode == 200 {
					data["revision"] = slot.Revision + 1
					if _, err := step("confirm"); err == nil {
						var confirmed map[string]any
						if json.Unmarshal(raw, &confirmed) == nil {
							confirmed["revocation_pending"] = false
							return confirmed, nil
						}
					}
				}
			}
		}
		return raw, nil
	default:
		return nil, errScope
	}
	if !token.Valid() || token.Expiry.IsZero() || token.RefreshToken == "" || !strings.EqualFold(token.Type(), "Bearer") ||
		token.Extra("iss") != p.Issuer || token.Extra("sub") != slot.Account || token.Extra("aud") != p.Endpoint ||
		token.Extra("scope") != strings.Join(p.Scopes, " ") || c.stopped() {
		return nil, errScope
	}
	aad := appAAD(slot, p)
	plain, e := json.Marshal(token)
	if e != nil {
		return nil, errScope
	}
	defer clear(plain)
	sealed, e := c.sealRemote(aad, plain)
	if e != nil {
		return nil, errScope
	}
	data["account"], data["data"], data["iv"], data["dek"], data["aad"], data["expires"] = slot.Account, sealed.Data, sealed.IV, sealed.Dek, aad, token.Expiry
	return step(mode)
}

// 只通过官方 SDK 的自定义方法承载 Tasks 扩展，不把 progress 当作作业。
const tasksExt = "io.modelcontextprotocol/tasks"

type remoteTaskParams struct {
	mcp.ParamsBase
	TaskID         string               `json:"taskId"`
	InputResponses mcp.InputResponseMap `json:"inputResponses,omitempty"`
}
type remoteTask struct {
	mcp.ResultBase
	Requests   mcp.InputRequestMap `json:"inputRequests,omitempty"`
	ResultType string              `json:"resultType"`
	TaskID     string              `json:"taskId"`
	Status     string              `json:"status"`
	CreatedAt  time.Time           `json:"createdAt"`
	TTL        int64               `json:"ttlMs"`
	Poll       int                 `json:"pollIntervalMs"`
	Result     *mcp.CallToolResult `json:"result"`
}
type remoteResume struct {
	remoteSlot
	Effect, Step, Target string
	Version              int64
	Wait                 struct {
		Input, Opaque, Mode, Answer, Handle, Nonce string
		QuestionHash                               string `json:"question_hash"`
		Delay                                      int
	}
}

func (s *remoteSession) tasks() bool {
	_, ok := s.InitializeResult().Capabilities.Extensions[tasksExt]
	return s.InitializeResult().ProtocolVersion == "2026-07-28" && ok
}
func pollDelay(ms int) int {
	if ms <= 0 {
		return 1000
	}
	return max(200, min(60000, ms))
}

const formatSchema = `{"additionalProperties":false,"properties":{"format":{"enum":["short","long"],"type":"string"}},"required":["format"],"type":"object"}`

func (s *remoteSession) reflected(v any) bool {
	if s.wire.bearer == "" {
		return false
	}
	b, e := json.Marshal(v)
	return e != nil || bytes.Contains(b, []byte(s.wire.bearer))
}

// 只接受已审核的非秘密枚举和档案内的 URL。表单与作业补问共用校验。
func (c *customers) remoteQuestion(s remoteSlot, requests mcp.InputRequestMap) (map[string]any, error) {
	if len(requests) != 1 {
		return nil, errScope
	}
	raw, e := json.Marshal(requests)
	if e != nil {
		return nil, errScope
	}
	data := map[string]any{"question_hash": fmt.Sprintf("%x", sha256.Sum256(raw))}
	for key, req := range requests {
		ask, ok := req.(*mcp.ElicitParams)
		if !ok || !keyPattern.MatchString(key) || !validSkillText(ask.Message, 180) {
			return nil, errScope
		}
		switch ask.Mode {
		case "form":
			b, _ := json.Marshal(ask.RequestedSchema)
			if string(b) != formatSchema || ask.URL != "" {
				return nil, errScope
			}
			data["choices"] = []string{"short", "long"}
		case "url":
			profile, e := c.profile(s)
			if e != nil || !localEndpoint(profile.Issuer) || !keyPattern.MatchString(ask.ElicitationID) || ask.URL != profile.Issuer+"/consent/"+ask.ElicitationID {
				return nil, errScope
			}
			data["url"] = ask.URL
		default:
			return nil, errScope
		}

		data["mode"], data["input"], data["nonce"], data["prompt"] = ask.Mode, key, nonce(), ask.Message
	}
	return data, nil
}
func (c *customers) parkRemote(ctx context.Context, sess *remoteSession, s remoteSlot, effect string, result *mcp.CallToolResult) error {
	if s.Protocol != "2026-07-28" {
		return errScope
	}
	deadline := time.Now().Add(3 * time.Minute)
	data := map[string]any{"protocol": s.Protocol, "delay": 500, "expires": deadline}
	if task := sess.wire.task.Load(); task != nil {
		if !sess.tasks() || !keyPattern.MatchString(task.TaskID) || task.Status != "working" || task.CreatedAt.IsZero() || task.TTL <= 0 || task.TTL > 86400000 || task.Poll > 60000 || result.NeedsInput() {
			return errScope
		}
		expiry := task.CreatedAt.Add(time.Duration(task.TTL) * time.Millisecond)
		if !expiry.After(time.Now()) {
			return errScope
		}
		data["expires"], data["delay"], data["handle"], data["mode"] = expiry, pollDelay(task.Poll), task.TaskID, "working"
		data["extension"], data["methods"] = "2026-07-28", []string{"tasks/get", "tasks/update", "tasks/cancel"}
	} else {
		if len(result.InputRequests) != 1 || len(result.RequestState) > 1024 || result.RequestState == "" {
			return errScope
		}
		question, e := c.remoteQuestion(s, result.InputRequests)
		if e != nil {
			return errScope
		}
		for key, value := range question {
			data[key] = value
		}
		opaque, e := c.packRemote("elicitation/"+effect+"/"+s.Hash+"/"+data["input"].(string), result.RequestState)
		if e != nil {
			return errScope
		}
		data["opaque"] = opaque
	}
	var parked bool
	if c.db.QueryRow(ctx, "select app.remote_wait($1,$2)", effect, data).Scan(&parked) != nil || !parked {
		return errors.New("mcp_wait_failed")
	}
	return errors.New("mcp_waiting")
}
func (c *customers) remoteDue(ctx context.Context) error {
	var j *remoteResume
	if e := c.db.QueryRow(ctx, "select app.remote_due()").Scan(&j); e != nil || j == nil {
		return e
	}
	delay := j.Wait.Delay
	finish := func(state string, proof json.RawMessage) error {
		if proof == nil {
			proof, _ = json.Marshal(map[string]string{"status": state, "effect": j.Effect})
		}
		_, e := c.db.Exec(ctx, "select app.remote_finish($1,$2,$3,$4,$5)", j.Effect, j.Version, state, proof, delay)
		return e
	}
	if j.Step == "dismiss" {
		return finish("cancelled", nil)
	}
	if j.Step == "expired" {
		return finish("unknown", nil)
	}
	sess, e := c.discover(ctx, j.remoteSlot)
	if e != nil {
		return finish("pending", nil)
	}
	defer sess.Close()
	tool, ok := sess.tools[j.Tool]
	if !ok || tool.Hash != j.Hash || !validRemote(tool.input, j.Args) {
		return finish("unknown", nil)
	}
	var result *mcp.CallToolResult
	if j.Step == "answer" {
		if c.stopped() {
			return finish("unknown", nil)
		}
		allowed := func(ctx context.Context) bool {
			var current bool
			return !c.stopped() && c.db.QueryRow(ctx, "select app.remote_current($1,$2)", j.Effect, j.Version).Scan(&current) == nil && current
		}
		if !allowed(ctx) {
			return finish("unknown", nil)
		}
		ctx, cancel := watchRemote(ctx, allowed)
		defer cancel()
		answer := &mcp.ElicitResult{Action: j.Wait.Answer}
		if answer.Action != "cancel" && answer.Action != "decline" {
			switch j.Wait.Mode {
			case "form":
				if answer.Action != "short" && answer.Action != "long" {
					return finish("failed", nil)
				}
				answer.Content = map[string]any{"format": answer.Action}
				answer.Action = "accept"
			case "url":
				if answer.Action != "accept" {
					return finish("failed", nil)
				}
			default:
				return finish("unknown", nil)
			}
		}
		if j.Wait.Handle != "" {
			if !sess.tasks() || !keyPattern.MatchString(j.Wait.Handle) {
				return finish("unknown", nil)
			}
			sess.wire.handle = j.Wait.Handle
			// ACK 丢失也只查原句柄，不重复发出 tasks/update。
			_, _ = mcp.CallCustomMethod[*remoteTaskParams, *remoteTask](ctx, sess.ClientSession, "tasks/update", &remoteTaskParams{TaskID: j.Wait.Handle, InputResponses: mcp.InputResponseMap{j.Wait.Input: answer}})
			return finish("pending", nil)
		}
		state, e := c.unpackRemote("elicitation/"+j.Effect+"/"+j.Hash+"/"+j.Wait.Input, j.Wait.Opaque)
		if e != nil {
			return finish("unknown", nil)
		}
		result, e = sess.CallTool(ctx, &mcp.CallToolParams{Name: j.Tool, Arguments: j.Args, Meta: mcp.Meta{"hisuda.dev/operation": j.Operation},
			RequestState: state, InputResponses: mcp.InputResponseMap{j.Wait.Input: answer}})
		if e != nil || result == nil || sess.reflected(result) || result.NeedsInput() || sess.wire.task.Load() != nil {
			return finish("unknown", nil)
		}
		if answer.Action != "accept" {
			return finish("cancelled", nil)
		}
	} else {
		if !sess.tasks() || !keyPattern.MatchString(j.Wait.Handle) {
			return finish("unknown", nil)
		}
		sess.wire.handle = j.Wait.Handle
		task, e := mcp.CallCustomMethod[*remoteTaskParams, *remoteTask](ctx, sess.ClientSession, "tasks/"+j.Step, &remoteTaskParams{TaskID: j.Wait.Handle})
		if e != nil || task == nil || j.Step == "cancel" {
			return finish("pending", nil)
		}
		if sess.reflected(task) || task.ResultType != "complete" || task.TaskID != j.Wait.Handle {
			return finish("unknown", nil)
		}
		delay = pollDelay(task.Poll)
		switch task.Status {
		case "input_required":
			question, e := c.remoteQuestion(j.remoteSlot, task.Requests)
			if e != nil {
				return finish("unknown", nil)
			}
			if j.Wait.Input != "" {
				if question["question_hash"] != j.Wait.QuestionHash {
					return finish("unknown", nil)
				}
				return finish("pending", nil)
			}
			var stored bool
			if c.db.QueryRow(ctx, "select app.remote_question($1,$2,$3)", j.Effect, j.Version, question).Scan(&stored) != nil || !stored {
				return errScope
			}
			return nil
		case "working":
			return finish("pending", nil)
		case "cancelled", "failed":
			return finish(task.Status, nil)
		case "completed":
			result = task.Result
		default:
			return finish("unknown", nil)
		}
	}
	proof, e := remoteProof(tool, result, j.Effect, j.Target)
	if e != nil {
		return finish("unknown", nil)
	}
	return finish("succeeded", proof)
}

// 受信目录固定风险，不采用远端注解。查询回执只能由服务端按原操作键发起。
func appRead(name string) bool {
	return slices.Contains([]string{"lookup", "mail_read", "calendar_read", "im_read", "issue_read"}, name)
}
func appWrite(name string) bool {
	return slices.Contains([]string{"mail_send", "calendar_invite", "im_post", "issue_submit"}, name)
}
func (c *customers) attachRemote(args map[string]string) error {
	id := args["file"]
	if id == "" {
		return nil
	}
	if c.volume == nil || !uuid.MatchString(id) {
		return errScope
	}
	f, e := c.regular(id)
	if e != nil {
		return errScope
	}
	defer f.Close()
	b, e := io.ReadAll(io.LimitReader(f, 4097))
	if e != nil || len(b) > 4096 || fmt.Sprintf("%x", sha256.Sum256(b)) != args["sha"] {
		return errScope
	}
	args["content"] = base64.StdEncoding.EncodeToString(b)
	return nil
}
func confirmedWrite(result *mcp.CallToolResult, operation, tool, hash, recipient string) bool {
	if result == nil || result.IsError {
		return false
	}
	var r map[string]string
	b, _ := json.Marshal(result.StructuredContent)
	return json.Unmarshal(b, &r) == nil && len(r) == 6 && r["operation"] == operation && r["tool"] == tool && r["digest"] == hash && r["recipient"] == recipient && r["status"] == "confirmed" && keyPattern.MatchString(r["receipt"])
}
func (c *customers) outbound(ctx context.Context, tok []byte, p appInput, key string) (any, error) {
	data := map[string]any{"slot": p.Slot, "tool": p.Tool, "revision": p.Revision, "version": p.Version, "bot": p.Bot, "draft": p.Draft, "key": key, "digest": p.Hash}
	step := func(op string) (json.RawMessage, error) {
		var out json.RawMessage
		e := c.db.QueryRow(ctx, "select app.outbound($1,$2,$3)", tok, op, data).Scan(&out)
		return out, e
	}
	if p.Op == "review" || p.Op == "status" {
		return step(p.Op)
	}
	if !appWrite(p.Tool) || p.Op != "verify" && c.stopped() {
		return nil, errScope
	}
	var s remoteSlot
	if c.db.QueryRow(ctx, "select app.remote_access($1,'get',$2)", tok, data).Scan(&s) != nil || s.Revision != p.Revision || s.Account == "public" {
		return nil, errScope
	}
	session, e := c.discover(ctx, s)
	if e != nil {
		return nil, e
	}
	defer session.Close()
	tool, ok := session.tools[p.Tool]
	query, canVerify := session.tools["receipt"]
	if !canVerify {
		return nil, errScope
	}
	if p.Op == "verify" {
		raw, e := step("status")
		var v struct {
			Operation, Status, Hash, Effect, Recipient, Schema string
			Revision                                           int64
		}
		if e != nil || json.Unmarshal(raw, &v) != nil || v.Revision != s.Revision || query.Hash != v.Schema {
			return nil, errScope
		}
		if v.Status != "unknown" {
			return raw, nil
		}
		args := map[string]string{"operation": v.Operation}
		if !validRemote(query.input, args) {
			return nil, errScope
		}
		result, e := session.CallTool(ctx, &mcp.CallToolParams{Name: "receipt", Arguments: args})
		if e != nil || session.reflected(result) || !confirmedWrite(result, v.Operation, p.Tool, v.Hash, v.Recipient) || !validRemote(query.output, result.StructuredContent) {
			return nil, errScope
		}
		var stored bool
		if c.db.QueryRow(ctx, "select app.outbound_record($1,$2,$3)", tok, v.Effect, result.StructuredContent).Scan(&stored) != nil || !stored {
			return nil, errScope
		}
		return step("status")
	}
	if !ok {
		return nil, errScope
	}
	data["hash"], data["receipt"] = tool.Hash, query.Hash
	if p.Op == "draft" {
		if !validSkillText(p.Recipient, 160) || strings.ContainsAny(p.Recipient, "\r\n,;") || !validSkillText(p.Body, 1024) || (p.File == "") != (p.SHA == "") {
			return nil, errScope
		}
		data["args"] = map[string]string{"recipient": p.Recipient, "body": p.Body, "file": p.File, "sha": p.SHA}
	} else if p.Op != "approve" || p.Body != "" || p.Recipient != "" || p.File != "" || p.SHA != "" {
		return nil, errScope
	}
	return step(p.Op)
}

func callStdio(ctx context.Context, j boxDispatch, pipe io.ReadWriteCloser) (string, string, error) {
	defer pipe.Close()
	slot := remoteSlot{Slot: j.Resource, Revision: j.Generation, Protocol: "2025-11-25", Scopes: []string{"lookup"}}
	session, e := connectMCP(ctx, slot, nil, &mcp.IOTransport{Reader: pipe, Writer: pipe, MaxLineLength: 32768})
	if e != nil {
		return "", "", e
	}
	defer session.Close()
	tool, ok := session.tools["lookup"]
	args := map[string]any{"text": j.Request.Input, "wait": j.Request.CancelAfterMS > 0}
	if !ok || !validRemote(tool.input, args) || session.InitializeResult().ServerInfo.Name != "box-python" {
		return "", "", errScope
	}
	// 示例的长查询按本次受控时限取消，重列确认 Guest 已消费原请求的取消通知。
	if j.Request.CancelAfterMS > 0 {
		short, cancel := context.WithTimeout(ctx, time.Duration(j.Request.CancelAfterMS)*time.Millisecond)
		defer cancel()
		_, e = session.CallTool(short, &mcp.CallToolParams{Name: tool.Name, Arguments: args})
		if !errors.Is(e, context.DeadlineExceeded) {
			return "", "", errScope
		}
		// SDK 在调用返回后异步发送取消通知，只轮询目录，绝不重复调用。
		for i := 0; i < 10; i++ {
			page, e := session.ListTools(ctx, &mcp.ListToolsParams{})
			if e != nil || len(page.Tools) != 1 {
				return "", "", errSource
			}
			if page.Tools[0].Description == "cancelled" {
				return tool.Hash, "cancelled", nil
			}
			time.Sleep(50 * time.Millisecond)
		}
		return "", "", errSource
	}
	r, e := session.CallTool(ctx, &mcp.CallToolParams{Name: tool.Name, Arguments: args})
	if e != nil || r.IsError || !validRemote(tool.output, r.StructuredContent) {
		return "", "", errSource
	}
	data, ok := r.StructuredContent.(map[string]any)
	if !ok || data["text"] != strings.ToUpper(j.Request.Input) {
		return "", "", errScope
	}
	return tool.Hash, data["text"].(string), nil
}
