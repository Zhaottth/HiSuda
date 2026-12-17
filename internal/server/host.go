package server

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"github.com/pelletier/go-toml/v2"
	"io"
	"net/http"
	"net/netip"
	"os"
	"time"

	"github.com/Zhaottth/HiSuda/internal/host"
)

// HostProbe 只用于受信部署检查。调用方不能传入 URL、挂载或任意命令。
type HostProbe struct {
	Address  netip.AddrPort
	Roots    *x509.CertPool
	Identity tls.Certificate
}

func (h HostProbe) Check(ctx context.Context, p host.Permit) (host.Observation, error) {
	var result host.Observation
	signer, ok := h.Identity.PrivateKey.(ed25519.PrivateKey)
	if !ok || len(signer) != ed25519.PrivateKeySize || !p.ValidTarget() || h.Roots == nil || h.Address.Addr() != netip.MustParseAddr("127.0.0.1") || h.Address.Port() < 1024 {
		return result, errors.New("invalid_probe_identity")
	}
	p.BodyHash = host.ProbeHash()
	p.Issued = time.Now().Unix()
	p.Expires = p.Issued + 10
	raw, err := json.Marshal(host.Request{Permit: p, Signature: ed25519.Sign(signer, p.Message())})
	if err != nil {
		return result, errors.New("invalid_probe_permit")
	}
	req, err := http.NewRequestWithContext(ctx, "POST", "https://"+h.Address.String()+host.Operations, bytes.NewReader(raw))
	if err != nil {
		return result, errors.New("invalid_probe_endpoint")
	}
	req.Host = host.NodeName
	req.Header.Set("Content-Type", "application/json")
	cli := http.Client{Timeout: 5 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		Transport: &http.Transport{DisableKeepAlives: true, DisableCompression: true, MaxResponseHeaderBytes: 8192,
			TLSClientConfig: &tls.Config{Certificates: []tls.Certificate{h.Identity}, ServerName: host.NodeName, RootCAs: h.Roots, MinVersion: tls.VersionTLS13}}}
	res, err := cli.Do(req)
	if err != nil {
		return result, errors.New("host_probe_unconfirmed")
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		switch res.StatusCode {
		case 403:
			return result, errors.New("host_probe_denied")
		case 409:
			return result, errors.New("host_probe_replayed")
		case 502:
			return result, errors.New("cube_health_unconfirmed")
		default:
			return result, errors.New("host_probe_unconfirmed")
		}
	}
	b, err := io.ReadAll(io.LimitReader(res.Body, 4097))
	result = host.Observation{Permit: p, Health: "ok"}
	expected, encodeErr := json.Marshal(result)
	if err != nil || encodeErr != nil || len(b) > 4096 || !bytes.Equal(bytes.TrimSpace(b), expected) {
		return host.Observation{}, errors.New("host_observation_mismatch")
	}
	return result, nil
}

// CheckHost 是一次显式部署检查，不打开客户入口，不生成用户任务。
func CheckHost(ctx context.Context, path string) error {
	var cfg struct {
		host.Scope
		Address   string `toml:"address"`
		Boot      string `toml:"boot_id"`
		Effect    string `toml:"effect_id"`
		Operation string `toml:"operation_key"`
	}
	f, err := os.Open(path)
	if err != nil {
		return errors.New("missing_probe_config")
	}
	defer f.Close()
	raw, err := io.ReadAll(io.LimitReader(f, 4097))
	if err != nil || len(raw) > 4096 || toml.NewDecoder(bytes.NewReader(raw)).DisallowUnknownFields().Decode(&cfg) != nil {
		return errors.New("invalid_probe_config")
	}
	addr, err := netip.ParseAddrPort(cfg.Address)
	if err != nil {
		return errors.New("invalid_probe_endpoint")
	}
	roots, err := host.Trust("HISUDA_PROBE_HOST_CA")
	if err != nil {
		return err
	}
	cert, err := tls.LoadX509KeyPair(os.Getenv("HISUDA_PROBE_CERT"), os.Getenv("HISUDA_PROBE_KEY"))
	if err != nil || cert.Leaf == nil || len(cert.Leaf.DNSNames) != 1 || cert.Leaf.DNSNames[0] != host.ServerName {
		return errors.New("invalid_probe_identity")
	}
	probe := HostProbe{Address: addr, Roots: roots, Identity: cert}
	_, err = probe.Check(ctx, host.Permit{Scope: cfg.Scope, Boot: cfg.Boot, Effect: cfg.Effect, Operation: cfg.Operation})
	return err
}
