package live

import (
	"bufio"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/server"
)

func check(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}
func random() string { var b [32]byte; rand.Read(b[:]); return hex.EncodeToString(b[:]) }

type client struct {
	*http.Client
	url, token string
}

func (c client) call(t *testing.T, path, key, body string, status int) *http.Response {
	t.Helper()
	method := "POST"
	if body == "" {
		method = "GET"
	}
	req, err := http.NewRequest(method, c.url+path, strings.NewReader(body))
	check(t, err)
	req.Header.Set("Content-Type", "application/json")
	if key != "" {
		req.Header.Set("Idempotency-Key", key)
	}
	if c.token != "" {
		req.Header.Set("Authorization", "Bearer "+c.token)
	} else {
		req.Header.Set("Origin", c.url)
	}
	resp, err := c.Do(req)
	check(t, err)
	if resp.StatusCode != status {
		resp.Body.Close()
		t.Fatalf("%s wanted %d got %d", path, status, resp.StatusCode)
	}
	return resp
}
func (c client) expect(t *testing.T, path, key, body string, status int) {
	t.Helper()
	r := c.call(t, path, key, body, status)
	defer r.Body.Close()
	_, err := io.Copy(io.Discard, r.Body)
	check(t, err)
}
func (c client) epoch(t *testing.T) string {
	r := c.call(t, "/health", "", "", 200)
	defer r.Body.Close()
	var v struct{ Epoch string }
	check(t, json.NewDecoder(r.Body).Decode(&v))
	if v.Epoch == "" {
		t.Fatal("no boot id")
	}
	return v.Epoch + "."
}

func launch(t *testing.T, dir, token string, extra ...string) (client, func()) {
	t.Helper()
	ca, pemFile, keyFile := testTLS(t, dir)
	cfg := filepath.Join(dir, "dev.toml")
	check(t, os.WriteFile(cfg, []byte("[models]\nconfig_version = \""+runtime.DevVersion+"\"\nkey_ref = \"env:"+runtime.DevKey+"\"\n"), 0600))
	bin := filepath.Join(dir, "hisuda.exe")
	if len(extra) > 0 {
		cfg = "../../deploy/dev.toml"
		bin = filepath.Join(os.Getenv("HISUDA_TEST_DIR"), "hisuda")
	}
	cmd := exec.Command(bin, "serve", "--config", cfg)
	cmd.Env = append(extra, "PATH="+os.Getenv("PATH"), "SystemRoot="+os.Getenv("SystemRoot"), "HISUDA_TLS_CERT="+pemFile, "HISUDA_TLS_KEY="+keyFile, "HISUDA_DEV_TOKEN="+token)
	if os.Getenv("HISUDA_LIVE") == "T08.01" && token != "" {
		cmd.Env = append(cmd.Env, "HTTPS_PROXY="+os.Getenv("HTTPS_PROXY"), runtime.DevKey+"="+os.Getenv(runtime.DevKey))
	}
	stdout, err := cmd.StdoutPipe()
	check(t, err)
	cmd.Stderr = os.Stderr
	check(t, cmd.Start())
	stop := func() {
		if cmd.ProcessState == nil {
			check(t, cmd.Process.Kill())
			if cmd.Wait() == nil {
				t.Fatal("expected forced stop")
			}
		}
	}
	t.Cleanup(stop)
	line, err := bufio.NewReader(stdout).ReadString('\n')
	check(t, err)
	if !strings.Contains(line, "https://localhost:8000") {
		t.Fatal("missing listener")
	}
	t.Log("pid", cmd.Process.Pid, strings.TrimSpace(line))
	c := client{&http.Client{Timeout: 50 * time.Second, Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: ca}}}, "https://localhost:8000", token}
	t.Cleanup(c.CloseIdleConnections)
	return c, stop
}

type frame struct {
	Kind, Text string
	Usage      runtime.Usage
	Request    string `json:"request_id"`
	Provider   string `json:"provider_id"`
}

const invoke = "/dev/invoke"
const control = "/dev/control"
const prompt = `{"version":1,"text":"Count from 1 through 60 in order separated by spaces. Numbers only."}`

func stopBody(key string) string {
	return fmt.Sprintf(`{"version":1,"target":"%s","action":"cancel"}`, key)
}

func TestT0801(t *testing.T) {
	dir := t.TempDir()
	build := exec.Command("go", "build", "-mod=readonly", "-o", filepath.Join(dir, "hisuda.exe"), "../../cmd/hisuda")
	build.Env = append(os.Environ(), runtime.DevKey+"=")
	build.Stderr = os.Stderr
	check(t, build.Run())
	token := random()
	c, kill := launch(t, dir, token)
	epoch := c.epoch(t)
	other := c
	other.token = random()
	other.expect(t, invoke, epoch+"a", prompt, 401)
	c.expect(t, invoke, epoch+"a", strings.Replace(prompt, "1", "2", 1), 422)
	c.expect(t, invoke, epoch+"a", strings.Repeat("x", 4100), 413)
	c.expect(t, invoke, epoch+"a", `{"version":1,"text":"one","text":"two"}`, 422)
	c.expect(t, control, epoch+"c", `{"version":1,"target":"x","action":"retry"}`, 422)
	c.expect(t, control, epoch+"c", stopBody(epoch+"a"), 404)
	c.expect(t, "/internal/runtime", "", "", 404)
	kill()
	c, kill = launch(t, dir, token)
	c.expect(t, invoke, epoch+"a", prompt, 409)
	epoch = c.epoch(t)
	if os.Getenv("HISUDA_LIVE") != "T08.01" {
		r := c.call(t, invoke, epoch+"a", prompt, 200)
		b, e := io.ReadAll(r.Body)
		r.Body.Close()
		check(t, e)
		if !strings.Contains(string(b), "outcome_unknown") {
			t.Fatal("missing key did not stop")
		}
		t.Log("external calls disabled")
		return
	}
	for i := 0; i < 2; i++ {
		start := time.Now()
		key := fmt.Sprintf("%s%d", epoch, i)
		body := prompt
		if i == 1 {
			body = strings.Replace(prompt, "60", "200", 1)
		}
		r := c.call(t, invoke, key, body, 200)
		d := json.NewDecoder(r.Body)
		count := 0
		var answer strings.Builder
		for {
			var f frame
			check(t, d.Decode(&f))
			if f.Kind == "running" {
				continue
			}
			if f.Kind == "text" {
				answer.WriteString(f.Text)
				count++
				if count == 1 {
					t.Log("first", time.Since(start))
					if i == 1 {
						before := time.Now()
						c.expect(t, control, epoch+"stop", stopBody(key), 200)
						t.Log("control", time.Since(before))
					}
				}
				continue
			}
			t.Log(i, f.Request, f.Provider, f.Kind, count, f.Usage, time.Since(start))
			if i == 0 {
				parts := strings.Fields(answer.String())
				if f.Kind != "completed" || len(parts) != 60 || count < 2 || f.Usage.State != "confirmed" {
					t.Fatal("stream not verified")
				}
				for n, s := range parts {
					if s != fmt.Sprint(n+1) {
						t.Fatal("sequence")
					}
				}
			} else if f.Kind != "stopped_outcome_unknown" || count == 0 {
				t.Fatal("cancel not verified")
			}
			r.Body.Close()
			replay := c.call(t, invoke, key, body, 200)
			var same frame
			check(t, json.NewDecoder(replay.Body).Decode(&same))
			replay.Body.Close()
			if same.Request != f.Request || same.Kind != f.Kind {
				t.Fatal("replay")
			}
			break
		}
	}
	kill()
}

// Hold only the transport boundary. HTTP, control and the agent loop are real.
type slow struct{ calls atomic.Int32 }

func (s *slow) Complete(context.Context, *runtime.ModelRequest) (runtime.ModelReply, error) {
	panic("not streaming")
}
func (s *slow) Stream(ctx context.Context, r *runtime.ModelRequest, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
	spec, e := r.Claim()
	if e != nil {
		return runtime.ModelEnd{}, e
	}
	s.calls.Add(1)
	if err := emit(runtime.ModelDelta{Text: "first"}); err != nil {
		return runtime.ModelEnd{}, err
	}
	<-ctx.Done()
	return runtime.ModelEnd{ModelReply: runtime.ModelReply{RequestID: spec.RequestID}}, ctx.Err()
}
func TestDeveloperCapacity(t *testing.T) {
	m := new(slow)
	token := random()
	h, e := server.DevHandler(m, token)
	check(t, e)
	srv := httptest.NewTLSServer(h)
	defer srv.Close()
	c := client{srv.Client(), srv.URL, token}
	c.Timeout = 5 * time.Second
	epoch := c.epoch(t)
	a := c.call(t, invoke, epoch+"a", prompt, 200)
	defer a.Body.Close()
	b := c.call(t, invoke, epoch+"b", prompt, 200)
	defer b.Body.Close()
	for _, r := range []*http.Response{a, b} {
		d := json.NewDecoder(r.Body)
		var f frame
		check(t, d.Decode(&f))
		check(t, d.Decode(&f))
		if f.Text != "first" {
			t.Fatal("no text")
		}
	}
	c.expect(t, invoke, epoch+"c", prompt, 429)
	c.expect(t, invoke, epoch+"a", strings.Replace(prompt, "60", "70", 1), 409)
	// Saturate the separate ordinary HTTP admission limit with incomplete bodies.
	slowCtx, release := context.WithCancel(t.Context())
	defer release()
	for range 6 {
		rd, wr := io.Pipe()
		defer wr.Close()
		req, err := http.NewRequestWithContext(slowCtx, "POST", c.url+invoke, rd)
		check(t, err)
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Idempotency-Key", epoch+"a")
		go func() {
			if res, err := c.Do(req); err == nil {
				res.Body.Close()
			}
		}()
		_, err = io.WriteString(wr, "{")
		check(t, err)
	}
	deadline := time.Now().Add(time.Second)
	for {
		res, err := http.NewRequest("POST", c.url+invoke, strings.NewReader(prompt))
		check(t, err)
		res.Header.Set("Authorization", "Bearer "+token)
		res.Header.Set("Content-Type", "application/json")
		res.Header.Set("Idempotency-Key", epoch+"a")
		got, err := c.Do(res)
		check(t, err)
		got.Body.Close()
		if got.StatusCode == 429 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("ordinary queue not full")
		}
	}
	c.expect(t, control, epoch+"stop", stopBody(epoch+"a"), 200)
	release()
	c.expect(t, control, epoch+"stop", stopBody(epoch+"a"), 200)
	c.expect(t, control, epoch+"stop", stopBody(epoch+"b"), 409)
	tail, e := io.ReadAll(a.Body)
	check(t, e)
	if !strings.Contains(string(tail), "stopped_outcome_unknown") {
		t.Fatal("missing cancellation")
	}
	b.Body.Close()
	c.expect(t, invoke, epoch+"b", prompt, 200)
	if m.calls.Load() != 2 {
		t.Fatal("duplicate")
	}
}

func testTLS(t *testing.T, dir string) (*x509.CertPool, string, string) {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	check(t, err)
	crt := &x509.Certificate{SerialNumber: big.NewInt(1), DNSNames: []string{"localhost"}, NotBefore: time.Now().Add(-time.Minute), NotAfter: time.Now().Add(time.Hour)}
	der, err := x509.CreateCertificate(rand.Reader, crt, crt, &priv.PublicKey, priv)
	check(t, err)
	ca := x509.NewCertPool()
	cert, err := x509.ParseCertificate(der)
	check(t, err)
	ca.AddCert(cert)
	pk, err := x509.MarshalPKCS8PrivateKey(priv)
	check(t, err)
	write := func(name string, data []byte) string {
		p := filepath.Join(dir, name)
		check(t, os.WriteFile(p, data, 0600))
		return p
	}
	pemFile := write("cert", pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}))
	keyFile := write("key", pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: pk}))
	return ca, pemFile, keyFile
}
