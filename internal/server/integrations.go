package server

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"io"
	"math"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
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
