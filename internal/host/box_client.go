package host

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/netip"
	"strings"
	"time"
)

// BoxClient 是 Host 侧访问隔离 Cube 管理面与 Guest 数据面的受控客户端。
// 管理密钥仅留在管理面通道，数据面通道只携带每 Box 独立短令牌。
type BoxClient struct {
	MgmtAddr netip.AddrPort
	DataAddr netip.AddrPort
	Roots    *x509.CertPool
	MgmtKey  string
	initKey  string
	Template string
	mgmtHTTP *http.Client
	dataHTTP *http.Client
}

// NewBoxClient 构建管理/数据双通道隔离的 TLS 1.3 客户端。
func NewBoxClient(mgmtAddr, dataAddr netip.AddrPort, roots *x509.CertPool, mgmtKey, template string) (*BoxClient, error) {
	if !loopback(mgmtAddr.String(), false) || !loopback(dataAddr.String(), false) || mgmtAddr == dataAddr || !sandboxID.MatchString(template) || roots == nil || strings.TrimSpace(mgmtKey) == "" || strings.TrimSpace(template) == "" {
		return nil, errors.New("invalid_box_client_config")
	}
	tlsCfg := &tls.Config{
		MinVersion: tls.VersionTLS13,
		ServerName: GatewayName,
		RootCAs:    roots,
	}
	tr := func() *http.Transport {
		return &http.Transport{
			DisableKeepAlives:      true,
			DisableCompression:     true,
			MaxResponseHeaderBytes: 8192,
			TLSClientConfig:        tlsCfg,
		}
	}
	return &BoxClient{
		MgmtAddr: mgmtAddr,
		DataAddr: dataAddr,
		Roots:    roots,
		MgmtKey:  strings.TrimSpace(mgmtKey),
		Template: strings.TrimSpace(template),
		mgmtHTTP: &http.Client{Timeout: 35 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }, Transport: tr()},
		dataHTTP: &http.Client{Timeout: 35 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }, Transport: tr()},
	}, nil
}

// BoxInstance 描述真实创建的微虚拟机及其数据面独立令牌。
type BoxInstance struct {
	SandboxID string
	SandboxIP string
	BoxToken  string
}

// createBox 创建无头微虚拟机，强制禁用外网并校验单位（毫核/MiB），随后初始化每 Box 独立令牌。
func (c *BoxClient) createBox(ctx context.Context, opKey string, cpuMilli, memMiB int, bind func(*BoxInstance) error) (*BoxInstance, error) {
	if cpuMilli <= 0 || memMiB < 128 || memMiB%128 != 0 {
		return nil, errors.New("invalid_box_resources")
	}
	payload := map[string]any{
		"templateID":          c.Template,
		"cpu":                 cpuMilli,
		"memory":              memMiB,
		"allowInternetAccess": false,
		"allowPublicTraffic":  false,
		"metadata":            map[string]string{"hisuda_op": opKey},
	}
	raw, _ := json.Marshal(payload)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "https://"+c.MgmtAddr.String()+"/sandboxes", bytes.NewReader(raw))
	if err != nil {
		return nil, err
	}
	req.Host = GatewayName
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-API-Key", c.MgmtKey)
	// 即使创建响应中断也只核对清单。拒绝、未知或无唯一绑定时不自动重发。
	res, sendErr := c.mgmtHTTP.Do(req)
	var out struct{ SandboxID string }
	if sendErr == nil {
		defer res.Body.Close()
		if res.StatusCode != http.StatusCreated && res.StatusCode != http.StatusOK {
			return nil, fmt.Errorf("create_box_http_%d", res.StatusCode)
		}
		if err := json.NewDecoder(io.LimitReader(res.Body, 64<<10)).Decode(&out); err != nil {
			out.SandboxID = ""
		}
	}
	found, e := c.findCreation(ctx, opKey)
	if e != nil || out.SandboxID != "" && found != out.SandboxID {
		return nil, errors.New("create_not_confirmed")
	}
	out.SandboxID = found
	ip, err := c.LookupSandboxIP(ctx, out.SandboxID)
	if err != nil {
		// 创建后失联只保留原操作供核查，不盲目重发或销毁。
		return nil, err
	}
	var tokBytes [24]byte
	_, _ = rand.Read(tokBytes[:])
	boxTok := hex.EncodeToString(tokBytes[:])
	inst := &BoxInstance{SandboxID: out.SandboxID, SandboxIP: ip, BoxToken: boxTok}
	if err := bind(inst); err != nil {
		return nil, err
	}
	if err := c.initGuest(ctx, ip, boxTok); err != nil {
		// 创建后失联只保留原操作供核查，不盲目重发或销毁。
		return nil, err
	}
	return inst, nil
}

// 仅按原操作键查授权节点的清单。列表缺失、重复或规格不符都不能再开一台。
func (c *BoxClient) findCreation(ctx context.Context, op string) (string, error) {
	req, err := http.NewRequestWithContext(ctx, "GET", "https://"+c.MgmtAddr.String()+"/sandboxes", nil)
	if err != nil {
		return "", err
	}
	req.Host = GatewayName
	req.Header.Set("X-API-Key", c.MgmtKey)
	resp, err := c.mgmtHTTP.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	var rows []struct {
		SandboxID, Alias, TemplateID, State string
		CPUMilli, MemoryMB                  int
		Metadata                            map[string]string
	}
	buf, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20+1))
	if err != nil || len(buf) > 1<<20 || resp.StatusCode != 200 || json.Unmarshal(buf, &rows) != nil {
		return "", errors.New("inventory_unconfirmed")
	}
	id := ""
	for _, row := range rows {
		if row.Metadata["hisuda_op"] != op {
			continue
		}
		if id != "" || !sandboxID.MatchString(row.SandboxID) || row.Alias != c.Template && row.TemplateID != c.Template || row.State != "running" || row.CPUMilli != 1000 || row.MemoryMB != 1024 {
			return "", errors.New("inventory_mismatch")
		}
		id = row.SandboxID
	}
	if id == "" {
		return "", errors.New("creation_unconfirmed")
	}
	return id, nil
}

// LookupSandboxIP 从管理面只读查询微虚拟机内网 IP。
func (c *BoxClient) LookupSandboxIP(ctx context.Context, sandboxID string) (string, error) {
	u := fmt.Sprintf("https://%s/cube/sandbox/info?sandbox_id=%s&instance_type=cubebox", c.MgmtAddr.String(), sandboxID)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if err != nil {
		return "", err
	}
	req.Host = GatewayName
	req.Header.Set("X-API-Key", c.MgmtKey)
	res, err := c.mgmtHTTP.Do(req)
	if err != nil {
		return "", err
	}
	defer res.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(res.Body, 64<<10))
	if res.StatusCode != http.StatusOK {
		return "", fmt.Errorf("lookup_ip_http_%d", res.StatusCode)
	}
	var out struct {
		Data []struct {
			SandboxIP string `json:"sandbox_ip"`
		} `json:"data"`
	}
	if err := json.Unmarshal(body, &out); err != nil || len(out.Data) != 1 || out.Data[0].SandboxIP == "" {
		return "", errors.New("sandbox_ip_unavailable")
	}
	ip, err := netip.ParseAddr(out.Data[0].SandboxIP)
	if err != nil || !netip.MustParsePrefix("10.213.0.0/24").Contains(ip) || ip.As4()[3] < 2 || ip.As4()[3] > 254 {
		return "", errors.New("guest_address_out_of_range")
	}
	return ip.String(), nil
}

// DestroyBox 销毁微虚拟机。
func (c *BoxClient) DestroyBox(ctx context.Context, sandboxID string) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodDelete, "https://"+c.MgmtAddr.String()+"/sandboxes/"+sandboxID, nil)
	if err != nil {
		return err
	}
	req.Host = GatewayName
	req.Header.Set("X-API-Key", c.MgmtKey)
	res, err := c.mgmtHTTP.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusNoContent && res.StatusCode != http.StatusOK && res.StatusCode != http.StatusNotFound {
		return fmt.Errorf("destroy_box_http_%d", res.StatusCode)
	}
	return nil
}

// GetSandboxStatus 查询微虚拟机当前状态，404 返回 "destroyed"。
func (c *BoxClient) GetSandboxStatus(ctx context.Context, sandboxID string) (string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://"+c.MgmtAddr.String()+"/sandboxes/"+sandboxID, nil)
	if err != nil {
		return "", err
	}
	req.Host = GatewayName
	req.Header.Set("X-API-Key", c.MgmtKey)
	res, err := c.mgmtHTTP.Do(req)
	if err != nil {
		return "unknown", err
	}
	defer res.Body.Close()
	if res.StatusCode == http.StatusNotFound {
		return "destroyed", nil
	}
	if res.StatusCode != http.StatusOK {
		return "unknown", fmt.Errorf("get_box_http_%d", res.StatusCode)
	}
	var out struct {
		State string `json:"state"`
	}
	if err := json.NewDecoder(io.LimitReader(res.Body, 64<<10)).Decode(&out); err != nil {
		return "unknown", err
	}
	return out.State, nil
}

func (c *BoxClient) initGuest(ctx context.Context, ip, boxTok string) error {
	raw, _ := json.Marshal(map[string]any{"accessToken": boxTok})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, fmt.Sprintf("https://%s/box/%s/init", c.DataAddr.String(), ip), bytes.NewReader(raw))
	if err != nil {
		return err
	}
	req.Host = GatewayName
	req.Header.Set("Content-Type", "application/json")
	if c.initKey == "" {
		return errors.New("missing_guest_bootstrap")
	}
	req.Header.Set("X-Hisuda-Init", c.initKey)
	res, err := c.dataHTTP.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusNoContent {
		return fmt.Errorf("guest_init_http_%d", res.StatusCode)
	}
	return nil
}

func (c *BoxClient) doDataJSON(ctx context.Context, method, ip, path, boxTok string, in any, out any, extraHeaders map[string]string) (int, error) {
	var bodyReader io.Reader
	if in != nil {
		raw, err := json.Marshal(in)
		if err != nil {
			return 0, err
		}
		bodyReader = bytes.NewReader(raw)
	}
	req, err := http.NewRequestWithContext(ctx, method, fmt.Sprintf("https://%s/box/%s%s", c.DataAddr.String(), ip, path), bodyReader)
	if err != nil {
		return 0, err
	}
	req.Host = GatewayName
	if in != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if boxTok != "" {
		req.Header.Set(guestBoxTokenHeader, boxTok)
	}
	for k, v := range extraHeaders {
		req.Header.Set(k, v)
	}
	res, err := c.dataHTTP.Do(req)
	if err != nil {
		return 0, err
	}
	defer res.Body.Close()
	rawOut, err := io.ReadAll(io.LimitReader(res.Body, 24<<20))
	if err != nil {
		return 0, errors.New("guest_incomplete")
	}
	if res.StatusCode == 400 || res.StatusCode == 403 || res.StatusCode == 404 || res.StatusCode == 409 || res.StatusCode == 413 || res.StatusCode == 429 {
		return res.StatusCode, guestRejected(res.StatusCode)
	}
	if res.StatusCode < 200 || res.StatusCode >= 300 || out != nil && len(rawOut) == 0 {
		return res.StatusCode, errors.New("guest_unconfirmed")
	}
	if out != nil && len(rawOut) > 0 {
		if err := json.Unmarshal(rawOut, out); err != nil {
			return res.StatusCode, err
		}
	}
	return res.StatusCode, nil
}

type guestRejected int

func (e guestRejected) Error() string { return fmt.Sprintf("guest_http_%d", int(e)) }

// ProbeGuest 检查 Guest 非特权身份及管理密钥剥离边界。
func (c *BoxClient) ProbeGuest(ctx context.Context, b *BoxInstance, injectMgmtHeader bool) (GuestProbeResult, error) {
	var res GuestProbeResult
	extra := map[string]string{}
	if injectMgmtHeader {
		extra["X-API-Key"] = "inert-header-check"
		extra["Authorization"] = "Bearer inert-header-check"
	}
	_, err := c.doDataJSON(ctx, http.MethodGet, b.SandboxIP, "/probe", b.BoxToken, nil, &res, extra)
	return res, err
}

// StartProcess 在 Guest 内启动命令（支持同 opKey 幂等复用）。
func (c *BoxClient) StartProcess(ctx context.Context, b *BoxInstance, req GuestProcessStart) (GuestProcessInfo, error) {
	var res GuestProcessInfo
	_, err := c.doDataJSON(ctx, http.MethodPost, b.SandboxIP, "/process/start", b.BoxToken, req, &res, nil)
	return res, err
}

// PollProcess 按游标增量拉取输出。
func (c *BoxClient) PollProcess(ctx context.Context, b *BoxInstance, handleID string, cursor, waitMS int64) (GuestProcessInfo, error) {
	var res GuestProcessInfo
	_, err := c.doDataJSON(ctx, http.MethodPost, b.SandboxIP, "/process/poll", b.BoxToken, map[string]any{
		"handle_id": handleID,
		"cursor":    cursor,
		"wait_ms":   waitMS,
	}, &res, nil)
	return res, err
}

// KillProcess 整组终止命令或 PTY 进程树。
func (c *BoxClient) KillProcess(ctx context.Context, b *BoxInstance, handleID string) (GuestProcessInfo, error) {
	var res GuestProcessInfo
	_, err := c.doDataJSON(ctx, http.MethodPost, b.SandboxIP, "/process/kill", b.BoxToken, map[string]any{
		"handle_id": handleID,
	}, &res, nil)
	return res, err
}

// StartPTY 启动交互式 PTY。
func (c *BoxClient) StartPTY(ctx context.Context, b *BoxInstance, req GuestPTYStart) (GuestProcessInfo, error) {
	var res GuestProcessInfo
	_, err := c.doDataJSON(ctx, http.MethodPost, b.SandboxIP, "/pty/start", b.BoxToken, req, &res, nil)
	return res, err
}

// SendPTYInput 向 PTY 写入输入。
func (c *BoxClient) SendPTYInput(ctx context.Context, b *BoxInstance, handleID string, data []byte) error {
	_, err := c.doDataJSON(ctx, http.MethodPost, b.SandboxIP, "/pty/input", b.BoxToken, map[string]any{
		"handle_id": handleID,
		"data_b64":  base64.StdEncoding.EncodeToString(data),
	}, nil, nil)
	return err
}

// ResizePTY 调整 PTY 窗口大小。
func (c *BoxClient) ResizePTY(ctx context.Context, b *BoxInstance, handleID string, rows, cols uint16) error {
	_, err := c.doDataJSON(ctx, http.MethodPost, b.SandboxIP, "/pty/resize", b.BoxToken, map[string]any{
		"handle_id": handleID,
		"rows":      rows,
		"cols":      cols,
	}, nil, nil)
	return err
}

// WriteFile 向 Guest 工作目录写入字节流并校验 SHA-256。
func (c *BoxClient) WriteFile(ctx context.Context, b *BoxInstance, relPath string, data []byte, readOnly bool) (GuestFileResult, error) {
	var res GuestFileResult
	sum := fmt.Sprintf("%x", sha256.Sum256(data))
	_, err := c.doDataJSON(ctx, http.MethodPost, b.SandboxIP, "/files/write", b.BoxToken, GuestFileWrite{
		Path:     relPath,
		DataB64:  base64.StdEncoding.EncodeToString(data),
		SHA256:   sum,
		ReadOnly: readOnly,
	}, &res, nil)
	return res, err
}

// ReadFile 从 Guest 工作目录读取字节流并校验 SHA-256。
func (c *BoxClient) ReadFile(ctx context.Context, b *BoxInstance, relPath string) ([]byte, string, error) {
	var res GuestFileResult
	_, err := c.doDataJSON(ctx, http.MethodPost, b.SandboxIP, "/files/read", b.BoxToken, GuestFileRead{
		Path: relPath,
	}, &res, nil)
	if err != nil {
		return nil, "", err
	}
	raw, err := base64.StdEncoding.DecodeString(res.DataB64)
	if err != nil {
		return nil, "", err
	}
	sum := fmt.Sprintf("%x", sha256.Sum256(raw))
	if sum != res.SHA256 {
		return nil, "", errors.New("guest_file_sha256_mismatch")
	}
	return raw, sum, nil
}

const guestBoxTokenHeader = "X-Hisuda-Box-Token"

// GuestProcessStart 是 Guest 侧受控命令启动参数。
type GuestProcessStart struct {
	OperationKey string            `json:"operation_key"`
	Cmd          string            `json:"cmd"`
	Cwd          string            `json:"cwd,omitempty"`
	Env          map[string]string `json:"env,omitempty"`
	TimeoutMS    int64             `json:"timeout_ms,omitempty"`
}

// GuestPTYStart 是 Guest 侧交互终端启动参数。
type GuestPTYStart struct {
	OperationKey string            `json:"operation_key"`
	Rows         uint16            `json:"rows"`
	Cols         uint16            `json:"cols"`
	Cwd          string            `json:"cwd,omitempty"`
	Env          map[string]string `json:"env,omitempty"`
}

// GuestProcessInfo 是命令或 PTY 句柄的状态快照。
type GuestProcessInfo struct {
	HandleID   string `json:"handle_id"`
	PID        int    `json:"pid"`
	PGID       int    `json:"pgid"`
	TTY        string `json:"tty,omitempty"`
	Reused     bool   `json:"reused"`
	Running    bool   `json:"running"`
	Exited     bool   `json:"exited"`
	Killed     bool   `json:"killed"`
	ExitCode   int    `json:"exit_code"`
	Signal     string `json:"signal,omitempty"`
	Cursor     int64  `json:"cursor"`
	NextCursor int64  `json:"next_cursor"`
	DataB64    string `json:"data_b64,omitempty"`
}

// GuestFileWrite 是向受限工作目录写入字节流的请求。
type GuestFileWrite struct {
	Path     string `json:"path"`
	DataB64  string `json:"data_b64"`
	SHA256   string `json:"sha256"`
	ReadOnly bool   `json:"read_only,omitempty"`
}

// GuestFileRead 是从受限工作目录读取字节流的请求。
type GuestFileRead struct {
	Path     string `json:"path"`
	MaxBytes int64  `json:"max_bytes,omitempty"`
}

// GuestFileResult 是文件读写的校验回执。
type GuestFileResult struct {
	Path    string `json:"path"`
	Size    int64  `json:"size"`
	SHA256  string `json:"sha256"`
	DataB64 string `json:"data_b64,omitempty"`
}

// GuestProbeResult 仅回显非特权身份与请求头名称（不回显头值），用于证明管理密钥未入 Guest。
type GuestProbeResult struct {
	UID         int      `json:"uid"`
	GID         int      `json:"gid"`
	Workspace   string   `json:"workspace"`
	HeaderNames []string `json:"header_names"`
}
