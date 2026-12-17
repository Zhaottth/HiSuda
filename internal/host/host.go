// Package host 在独立执行节点核验服务身份与受限操作许可。
package host

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"regexp"
	"sync"
	"time"

	"github.com/pelletier/go-toml/v2"
)

const (
	Operations  = "/internal/host/operations"
	NodeName    = "host.hisuda.test"
	ServerName  = "server.hisuda.test"
	GatewayName = "cube.hisuda.test"
	CubeCommit  = "2e20c5e33cfc72febb80987eec03efe5af328c34"
)

var identifier = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

type Scope struct {
	Tenant     string `toml:"tenant" json:"tenant"`
	Resource   string `toml:"resource" json:"resource"`
	Policy     int64  `toml:"policy_epoch" json:"policy_epoch"`
	Generation int64  `toml:"generation" json:"box_generation"`
	Dispatch   int64  `toml:"dispatch_generation" json:"dispatch_generation"`
}

type config struct {
	Scope
	Listen  string `toml:"listen"`
	Gateway string `toml:"cube_gateway"`
	Commit  string `toml:"cube_commit"`
}

// 许可按当前启动代次签名，跨重启的旧票一律无效。
type Permit struct {
	Scope
	Boot      string `json:"boot_id"`
	Effect    string `json:"effect_id"`
	Operation string `json:"operation_key"`
	Issued    int64  `json:"issued_at"`
	Expires   int64  `json:"expires_at"`
	BodyHash  string `json:"body_hash"`
}

type Request struct {
	Permit    Permit `json:"permit"`
	Signature []byte `json:"signature"`
}

type Observation struct {
	Permit Permit `json:"permit"`
	Health string `json:"cube_health"`
}

func ProbeHash() string {
	return fmt.Sprintf("%x", sha256.Sum256([]byte("hisuda/v1/cube.health/"+CubeCommit)))
}
func (p Permit) ValidTarget() bool {
	boot, err := hex.DecodeString(p.Boot)
	return err == nil && len(boot) == 16 && identifier.MatchString(p.Effect) && identifier.MatchString(p.Operation) &&
		identifier.MatchString(p.Tenant) && identifier.MatchString(p.Resource) && p.Policy > 0 && p.Generation > 0 && p.Dispatch > 0
}

func (p Permit) Message() []byte {
	// 许可只有整数和字符串，用同一个结构生成签名输入。
	b, err := json.Marshal(p)
	if err != nil {
		return nil
	}
	return append([]byte("hisuda/host/v1\n"), b...)
}

func loopback(addr string, allowZero bool) bool {
	a, err := netip.ParseAddrPort(addr)
	return err == nil && a.Addr() == netip.MustParseAddr("127.0.0.1") && (a.Port() >= 1024 || allowZero && a.Port() == 0)
}

func load(path string) (config, error) {
	var c config
	f, err := os.Open(path)
	if err != nil {
		return c, errors.New("missing_host_config")
	}
	defer f.Close()
	raw, err := io.ReadAll(io.LimitReader(f, 4097))
	if err != nil || len(raw) > 4096 || toml.NewDecoder(bytes.NewReader(raw)).DisallowUnknownFields().Decode(&c) != nil ||
		!loopback(c.Listen, true) || !loopback(c.Gateway, false) || c.Commit != CubeCommit || !identifier.MatchString(c.Tenant) ||
		!identifier.MatchString(c.Resource) || c.Policy < 1 || c.Generation < 1 || c.Dispatch < 1 {
		return c, errors.New("invalid_host_config")
	}
	return c, nil
}

func Trust(ref string) (*x509.CertPool, error) {
	f, err := os.Open(os.Getenv(ref))
	if err != nil {
		return nil, errors.New("invalid_host_trust")
	}
	defer f.Close()
	b, err := io.ReadAll(io.LimitReader(f, 65537))
	roots := x509.NewCertPool()
	if err != nil || len(b) > 65536 || !roots.AppendCertsFromPEM(b) {
		return nil, errors.New("invalid_host_trust")
	}
	return roots, nil
}

type node struct {
	boxes *boxService
	config
	boot   string
	cube   *http.Client
	active chan struct{}
	mu     sync.Mutex
	seen   map[string]int64
}

// 只读短票在对外 I/O 前消费。启动代次重置后不得沿用原签名。
func (n *node) admit(p Permit) int {
	n.mu.Lock()
	defer n.mu.Unlock()
	now := time.Now().Unix()
	if p.Scope != n.Scope || p.Boot != n.boot || p.BodyHash != ProbeHash() || !p.ValidTarget() || p.Issued > now || p.Expires <= now || p.Issued < now-30 || p.Expires-p.Issued > 30 {
		return http.StatusForbidden
	}
	for k, v := range n.seen {
		if v <= now {
			delete(n.seen, k)
		}
	}
	if n.seen["e/"+p.Effect] > now || n.seen["o/"+p.Operation] > now {
		return http.StatusConflict
	}
	if len(n.seen) >= 2048 {
		return http.StatusTooManyRequests
	}
	n.seen["e/"+p.Effect] = p.Expires
	n.seen["o/"+p.Operation] = p.Expires
	return 0
}

func (n *node) healthy(ctx context.Context) bool {
	// 只访问部署配置中的受信代理。health 不证明版本、鉴权或 VM 能力。
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://"+n.Gateway+"/health", nil)
	if err != nil {
		return false
	}
	res, err := n.cube.Do(req)
	if err != nil {
		return false
	}
	defer res.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(res.Body, 1025))
	return err == nil && res.StatusCode == http.StatusOK && len(raw) <= 1024 && bytes.Equal(bytes.TrimSpace(raw), []byte(`{"status":"ok"}`))
}

func (n *node) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if r.Method != "POST" || (r.RequestURI != Operations && r.RequestURI != BoxOperations) || r.Host != NodeName || r.Header.Get("Content-Type") != "application/json" ||
		r.TLS == nil || len(r.TLS.VerifiedChains) == 0 {
		w.WriteHeader(http.StatusForbidden)
		return
	}
	peer := r.TLS.PeerCertificates[0]
	key, ok := peer.PublicKey.(ed25519.PublicKey)
	if !ok || len(peer.DNSNames) != 1 || peer.DNSNames[0] != ServerName {
		w.WriteHeader(http.StatusForbidden)
		return
	}
	select {
	case n.active <- struct{}{}:
		defer func() { <-n.active }()
	default:
		w.WriteHeader(http.StatusTooManyRequests)
		return
	}
	if r.RequestURI == BoxOperations {
		n.boxCall(w, r, key)
		return
	}
	var req Request
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 4096))
	if err != nil || json.Unmarshal(raw, &req) != nil {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	// 唯一内部编码，额外字段、重复键、路径或 URL 均不得进入执行域。
	canonical, err := json.Marshal(req)
	if err != nil || !bytes.Equal(raw, canonical) {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	if !ed25519.Verify(key, req.Permit.Message(), req.Signature) {
		w.WriteHeader(http.StatusForbidden)
		return
	}
	if code := n.admit(req.Permit); code != 0 {
		w.WriteHeader(code)
		return
	}
	ctx, cancel := context.WithDeadline(r.Context(), time.Unix(req.Permit.Expires, 0))
	defer cancel()
	if !n.healthy(ctx) {
		w.WriteHeader(http.StatusBadGateway)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	if err := json.NewEncoder(w).Encode(Observation{req.Permit, "ok"}); err != nil {
		return
	}
}

type hostErrors struct{}

// 不把对端证书细节、请求字段或网络地址写入日志。
func (hostErrors) Write(b []byte) (int, error) {
	log.Print("host_transport_error")
	return len(b), nil
}

func Serve(ctx context.Context, path string, out io.Writer) error {
	cfg, err := load(path)
	if err != nil {
		return err
	}
	for _, k := range []string{"HISUDA_API_PASSWORD", "HISUDA_RUNTIME_PASSWORD", "HISUDA_MIGRATION_PASSWORD", "HISUDA_OPENAI_TEST_KEY", "HISUDA_DEV_TOKEN", "PGPASSWORD", "PGPASSFILE", "DATABASE_URL", "OPENAI_API_KEY"} {
		if _, ok := os.LookupEnv(k); ok {
			return errors.New("mixed_host_credentials")
		}
	}
	ca, err := Trust("HISUDA_HOST_SERVER_CA")
	if err != nil {
		return err
	}
	gateway, err := Trust("HISUDA_HOST_CUBE_CA")
	if err != nil {
		return err
	}
	cert, err := tls.LoadX509KeyPair(os.Getenv("HISUDA_HOST_CERT"), os.Getenv("HISUDA_HOST_KEY"))
	if err != nil || cert.Leaf == nil || len(cert.Leaf.DNSNames) != 1 || cert.Leaf.DNSNames[0] != NodeName {
		return errors.New("invalid_host_identity")
	}
	var boot [16]byte
	rand.Read(boot[:])
	n := &node{config: cfg, boot: hex.EncodeToString(boot[:]), active: make(chan struct{}, 8), seen: make(map[string]int64)}
	n.cube = &http.Client{Timeout: 2 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		Transport: &http.Transport{DisableKeepAlives: true, DisableCompression: true, MaxResponseHeaderBytes: 8192,
			TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS13, RootCAs: gateway, ServerName: GatewayName}}}
	mode := "probe_only"
	n.boxes, err = openBoxService(gateway)
	if err != nil {
		return err
	}
	if n.boxes != nil {
		defer n.boxes.dir.Close()
		mode = "headless"
	}
	srv := &http.Server{Handler: n, ReadHeaderTimeout: 2 * time.Second, ReadTimeout: 3 * time.Second, WriteTimeout: 5 * time.Second, IdleTimeout: 5 * time.Second, MaxHeaderBytes: 8192,
		ErrorLog: log.New(hostErrors{}, "", 0), TLSConfig: &tls.Config{MinVersion: tls.VersionTLS13, ClientAuth: tls.RequireAndVerifyClientCert, ClientCAs: ca, Certificates: []tls.Certificate{cert}}}
	if n.boxes != nil {
		srv.WriteTimeout = 30 * time.Second
	}
	ln, err := net.Listen("tcp4", cfg.Listen)
	if err != nil {
		return errors.New("host_listen_failed")
	}
	defer ln.Close()
	if _, err := fmt.Fprintln(out, "host", ln.Addr(), n.boot, mode); err != nil {
		return errors.New("host_startup_failed")
	}
	done := make(chan error, 1)
	go func() { done <- srv.ServeTLS(ln, "", "") }()
	select {
	case <-ctx.Done():
		stop, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if err := srv.Shutdown(stop); err != nil {
			return errors.New("host_shutdown_unknown")
		}
		if !errors.Is(<-done, http.ErrServerClosed) {
			return errors.New("host_serve_failed")
		}
		return nil
	case <-done:
		return errors.New("host_serve_failed")
	}
}
