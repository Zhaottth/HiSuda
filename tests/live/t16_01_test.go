package live

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"math/big"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/host"
	"github.com/Zhaottth/HiSuda/internal/server"
	"github.com/pelletier/go-toml/v2"
)

func TestT1601(t *testing.T) {
	dir := os.Getenv("HISUDA_TEST_DIR")
	if dir == "" {
		t.Skip("requires isolated build from tests/pg.sh")
	}
	bin := filepath.Join(dir, "hisuda")
	raw, err := os.ReadFile("../../deploy/host.toml")
	check(t, err)
	var scope host.Scope
	check(t, toml.Unmarshal(raw, &scope))
	t.Run("config", func(t *testing.T) {
		path := filepath.Join(t.TempDir(), "host.toml")
		for _, tc := range []struct {
			body, reason string
			env          []string
		}{
			{string(raw) + "host_mount = true\n", "invalid_host_config", nil},
			{strings.Replace(string(raw), "127.0.0.1:0", "0.0.0.0:4430", 1), "invalid_host_config", nil},
			{strings.Replace(string(raw), host.CubeCommit, "unknown", 1), "invalid_host_config", nil},
			{strings.Replace(string(raw), "127.0.0.1:3000", "https://example.invalid", 1), "invalid_host_config", nil},
			{string(raw), "mixed_host_credentials", []string{"HISUDA_API_PASSWORD="}},
			{string(raw), "invalid_host_trust", nil},
		} {
			check(t, os.WriteFile(path, []byte(tc.body), 0600))
			cmd := exec.CommandContext(t.Context(), bin, "host", "--config", path)
			cmd.Env = append([]string{}, tc.env...)
			out, err := cmd.CombinedOutput()
			if err == nil || strings.TrimSpace(string(out)) != tc.reason {
				t.Fatalf("expected %s", tc.reason)
			}
		}
	})

	write, caFile, nodeCert, nodeKey, roots, identity, other, gateway := makeNodeIdentity(t)
	launchHost := func(t *testing.T, address, trust string) (server.HostProbe, host.Permit) {
		t.Helper()
		cfg := filepath.Join(t.TempDir(), "host.toml")
		check(t, os.WriteFile(cfg, bytes.Replace(raw, []byte("127.0.0.1:3000"), []byte(address), 1), 0600))
		// testing 会在 Cleanup 前取消子用例。保留 TERM 和有界收束窗口。
		ctx, cancel := context.WithTimeout(context.WithoutCancel(t.Context()), 15*time.Second)
		t.Cleanup(cancel)
		cmd := exec.CommandContext(ctx, bin, "host", "--config", cfg)
		cmd.Env = []string{"HISUDA_HOST_CERT=" + nodeCert, "HISUDA_HOST_KEY=" + nodeKey, "HISUDA_HOST_SERVER_CA=" + caFile, "HISUDA_HOST_CUBE_CA=" + trust}
		stdout, e := cmd.StdoutPipe()
		check(t, e)
		check(t, cmd.Start())
		t.Cleanup(func() {
			if cmd.ProcessState == nil {
				if e := cmd.Process.Signal(syscall.SIGTERM); e != nil {
					t.Error("host stop failed")
				}
				if e := cmd.Wait(); e != nil {
					t.Error("host shutdown failed")
				}
			}
		})
		line, e := bufio.NewReader(stdout).ReadString('\n')
		check(t, e)
		fields := strings.Fields(line)
		if len(fields) != 4 || fields[0] != "host" || len(fields[2]) != 32 || fields[3] != "probe_only" {
			t.Fatal("invalid host startup")
		}
		endpoint, e := netip.ParseAddrPort(fields[1])
		check(t, e)
		t.Log("isolated host PID", cmd.Process.Pid, "loopback", endpoint)
		return server.HostProbe{Address: endpoint, Identity: identity, Roots: roots}, host.Permit{Scope: scope, Boot: fields[2], Effect: "01673f1a-a99a-4aca-9696-84a0d5aaf551", Operation: "741aa8a8-29fa-476d-81f9-a30a124a0494"}
	}
	var old host.Permit
	var calls atomic.Int32
	var redirect atomic.Bool
	// 受控协议只验证 Host 出站请求，不能解锁真实节点。
	stub := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		if r.Method != "GET" || r.RequestURI != "/health" || r.Header.Get("Authorization") != "" || r.TLS == nil {
			t.Error("unexpected gateway request")
			w.WriteHeader(400)
			return
		}
		if redirect.Load() {
			http.Redirect(w, r, "/health", 307)
			return
		}
		fmt.Fprint(w, `{"status":"ok"}`)
	}))
	stub.TLS = &tls.Config{Certificates: []tls.Certificate{gateway}, MinVersion: tls.VersionTLS13}
	stub.StartTLS()
	defer stub.Close()
	t.Run("mtls", func(t *testing.T) {
		probe, p := launchHost(t, stub.Listener.Addr().String(), caFile)
		old = p
		rawPost := func(client tls.Certificate, req []byte) int {
			cli := &http.Client{Timeout: 4 * time.Second, Transport: &http.Transport{DisableKeepAlives: true, TLSClientConfig: &tls.Config{
				ServerName: host.NodeName, RootCAs: roots, Certificates: []tls.Certificate{client}, MinVersion: tls.VersionTLS13}}}
			r, e := http.NewRequest("POST", "https://"+probe.Address.String()+host.Operations, bytes.NewReader(req))
			check(t, e)
			r.Host = host.NodeName
			r.Header.Set("Content-Type", "application/json")
			res, e := cli.Do(r)
			if e != nil {
				return 0
			}
			res.Body.Close()
			return res.StatusCode
		}
		sign := func(permit host.Permit) []byte {
			body, e := json.Marshal(host.Request{Permit: permit, Signature: ed25519.Sign(identity.PrivateKey.(ed25519.PrivateKey), permit.Message())})
			check(t, e)
			return body
		}
		p.BodyHash = host.ProbeHash()
		p.Issued = time.Now().Unix()
		p.Expires = p.Issued + 10
		good := sign(p)
		if rawPost(tls.Certificate{}, good) != 0 || rawPost(other, good) != 403 {
			t.Fatal("wrong peer")
		}
		for _, change := range []func(*host.Permit){
			func(q *host.Permit) { q.Tenant = q.Effect }, func(q *host.Permit) { q.Resource = q.Effect },
			func(q *host.Permit) { q.Issued -= 40; q.Expires -= 40 }, func(q *host.Permit) { q.Expires += 60 },
			func(q *host.Permit) { q.Dispatch++ }, func(q *host.Permit) { q.Policy++ }, func(q *host.Permit) { q.Generation++ },
			func(q *host.Permit) { q.BodyHash = "invalid" },
		} {
			bad := p
			change(&bad)
			if code := rawPost(identity, sign(bad)); code != 403 {
				t.Fatal("bad scope", code)
			}
		}
		if rawPost(identity, bytes.Replace(good, []byte(p.Effect), []byte(p.Resource), 1)) != 403 {
			t.Fatal("bad signature")
		}
		for _, extra := range []string{`,"url":"https://example.invalid"}`, `,"host_mount":true}`} {
			if rawPost(identity, append(bytes.Clone(good[:len(good)-1]), extra...)) != 400 {
				t.Fatal("unapproved fields")
			}
		}
		if calls.Load() != 0 {
			t.Fatal("rejected request reached gateway")
		}
		result, e := probe.Check(t.Context(), p)
		check(t, e)
		if result.Health != "ok" || result.Permit.Effect != p.Effect {
			t.Fatal("missing observation")
		}
		if rawPost(identity, good) != 409 {
			t.Fatal("replay")
		}
		p.Operation = p.Resource
		if rawPost(identity, sign(p)) != 409 || calls.Load() != 1 {
			t.Fatal("duplicate effect")
		}
		redirect.Store(true)
		p.Effect = p.Tenant
		if _, e := probe.Check(t.Context(), p); e == nil || e.Error() != "cube_health_unconfirmed" || calls.Load() != 2 {
			t.Fatal("redirect or automatic retry")
		}
	})
	t.Run("restart", func(t *testing.T) {
		probe, p := launchHost(t, stub.Listener.Addr().String(), caFile)
		if old.Boot == "" || p.Boot == old.Boot {
			t.Fatal("missing boot rotation")
		}
		if _, e := probe.Check(t.Context(), old); e == nil || e.Error() != "host_probe_denied" {
			t.Fatal("old boot accepted")
		}
	})
	t.Run("server_cli", func(t *testing.T) {
		redirect.Store(false)
		before := calls.Load()
		probe, p := launchHost(t, stub.Listener.Addr().String(), caFile)
		b, e := x509.MarshalPKCS8PrivateKey(identity.PrivateKey)
		check(t, e)
		certPath := write("server.pem", pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: identity.Certificate[0]}))
		keyPath := write("server.key", pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: b}))
		cfg, e := toml.Marshal(struct {
			host.Scope
			Address   string `toml:"address"`
			Boot      string `toml:"boot_id"`
			Effect    string `toml:"effect_id"`
			Operation string `toml:"operation_key"`
		}{scope, probe.Address.String(), p.Boot, p.Effect, p.Operation})
		check(t, e)
		file := write("check.toml", cfg)
		for i, want := range []string{"cube_health_ok", "host_probe_replayed"} {
			cmd := exec.CommandContext(t.Context(), bin, "serve", "--config", file, "--check-host")
			cmd.Env = []string{"HISUDA_PROBE_CERT=" + certPath, "HISUDA_PROBE_KEY=" + keyPath, "HISUDA_PROBE_HOST_CA=" + caFile}
			out, e := cmd.CombinedOutput()
			if (e == nil) != (i == 0) || strings.TrimSpace(string(out)) != want || calls.Load() != before+1 {
				t.Fatal("server probe", i, want)
			}
		}
	})
	t.Run("isolated_node", func(t *testing.T) {
		// 开发执行节点只检查当前身份，禁止提权或切换内核。
		available := false
		for _, name := range []string{"/dev/kvm", "/dev/pvm"} {
			f, e := os.OpenFile(name, os.O_RDWR, 0)
			if e != nil {
				t.Log(name, "unavailable", e)
				continue
			}
			check(t, f.Close())
			available = true
		}
		if !available {
			t.Error("BLOCKED: no accessible KVM/PVM device")
		}
		addr, trust := os.Getenv("HISUDA_TEST_CUBE_GATEWAY"), os.Getenv("HISUDA_TEST_CUBE_CA")
		if addr == "" || trust == "" {
			t.Fatal("BLOCKED: no authorized CubeSandbox v0.9.0 gateway and CA")
		}
		probe, p := launchHost(t, addr, trust)
		_, e := probe.Check(t.Context(), p)
		check(t, e)
		t.Log("real Cube health only; version, image digest, storage and isolation require separate node evidence")
	})
}

func makeNodeIdentity(t *testing.T) (func(string, []byte) string, string, string, string, *x509.CertPool, tls.Certificate, tls.Certificate, tls.Certificate) {
	// 本次只用临时 CA 和独立身份。进程不继承专库、模型或现网凭据。
	home := t.TempDir()
	write := func(name string, data []byte) string {
		path := filepath.Join(home, name)
		check(t, os.WriteFile(path, data, 0600))
		return path
	}
	caPub, caKey, err := ed25519.GenerateKey(rand.Reader)
	check(t, err)
	ca := &x509.Certificate{SerialNumber: big.NewInt(1), IsCA: true, BasicConstraintsValid: true,
		KeyUsage: x509.KeyUsageCertSign, NotBefore: time.Now().Add(-time.Minute), NotAfter: time.Now().Add(time.Hour)}
	der, err := x509.CreateCertificate(rand.Reader, ca, ca, caPub, caKey)
	check(t, err)
	ca, err = x509.ParseCertificate(der)
	check(t, err)
	roots := x509.NewCertPool()
	roots.AddCert(ca)
	caFile := write("ca.pem", pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}))
	cert := func(name string, n int64, usage x509.ExtKeyUsage) tls.Certificate {
		pub, priv, e := ed25519.GenerateKey(rand.Reader)
		check(t, e)
		leaf := &x509.Certificate{SerialNumber: big.NewInt(n), DNSNames: []string{name}, KeyUsage: x509.KeyUsageDigitalSignature,
			ExtKeyUsage: []x509.ExtKeyUsage{usage}, NotBefore: ca.NotBefore, NotAfter: ca.NotAfter}
		b, e := x509.CreateCertificate(rand.Reader, leaf, ca, pub, caKey)
		check(t, e)
		return tls.Certificate{Certificate: [][]byte{b}, PrivateKey: priv}
	}
	node := cert(host.NodeName, 2, x509.ExtKeyUsageServerAuth)
	identity := cert(host.ServerName, 3, x509.ExtKeyUsageClientAuth)
	other := cert("other.hisuda.test", 4, x509.ExtKeyUsageClientAuth)
	gateway := cert(host.GatewayName, 5, x509.ExtKeyUsageServerAuth)
	nodeCert := write("node.pem", pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: node.Certificate[0]}))
	pk, err := x509.MarshalPKCS8PrivateKey(node.PrivateKey)
	check(t, err)
	nodeKey := write("node.key", pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: pk}))
	return write, caFile, nodeCert, nodeKey, roots, identity, other, gateway
}
