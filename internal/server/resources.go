package server

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/tls"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/netip"
	"os"
	"time"

	"github.com/Zhaottth/HiSuda/internal/host"
)

// Server 仅持签发身份，管理凭据、地址解析与每个 Box 的访问凭据都归 Host。
type boxEndpoint struct {
	address  string
	boot     string
	identity tls.Certificate
	client   *http.Client
	draining bool
}

func openBoxes() (*boxEndpoint, error) {
	addr := os.Getenv("HISUDA_BOX_ENDPOINT")
	if addr == "" {
		return nil, nil
	}
	endpoint, err := netip.ParseAddrPort(addr)
	boot := os.Getenv("HISUDA_BOX_BOOT")
	mode := os.Getenv("HISUDA_BOX_MODE")
	if err != nil || endpoint.Addr() != netip.MustParseAddr("127.0.0.1") || endpoint.Port() < 1024 || len(boot) != 32 ||
		mode != "headless" && mode != "drain" || os.Getenv("HISUDA_HOST_BOX_KEY") != "" {
		return nil, errors.New("invalid_box_endpoint")
	}
	roots, err := host.Trust("HISUDA_PROBE_HOST_CA")
	if err != nil {
		return nil, err
	}
	identity, err := tls.LoadX509KeyPair(os.Getenv("HISUDA_PROBE_CERT"), os.Getenv("HISUDA_PROBE_KEY"))
	if err != nil || identity.Leaf == nil || len(identity.Leaf.DNSNames) != 1 || identity.Leaf.DNSNames[0] != host.ServerName {
		return nil, errors.New("invalid_box_identity")
	}
	if _, ok := identity.PrivateKey.(ed25519.PrivateKey); !ok {
		return nil, errors.New("invalid_box_signer")
	}
	tr := &http.Transport{DisableKeepAlives: true, DisableCompression: true, MaxResponseHeaderBytes: 8192, TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS13, ServerName: host.NodeName, Certificates: []tls.Certificate{identity}, RootCAs: roots}}
	return &boxEndpoint{addr, boot, identity, &http.Client{Transport: tr, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}, mode == "drain"}, nil
}

func (c *customers) boxCommand(w http.ResponseWriter, r *http.Request, token []byte, parts []string) {
	if c.boxes == nil {
		reject(w, 503, "boxes_unavailable")
		return
	}
	if r.Method == "GET" && len(parts) == 1 && uuid.MatchString(parts[0]) {
		var status json.RawMessage
		if err := c.db.QueryRow(r.Context(), "select app.box_status($1,$2)", token, parts[0]).Scan(&status); err != nil {
			failure(w, err)
			return
		}
		reply(w, 200, status)
		return
	}
	if r.Method != "POST" || len(parts) != 0 {
		reject(w, 404, "not_found")
		return
	}
	var in struct {
		Version int    `json:"version"`
		Bot     string `json:"bot_id"`
		host.BoxAction
	}
	if !decodeLimit(w, r, &in, 16384, "version", "bot_id", "action", "box_id?", "generation?", "cpu_millicores?", "memory_mib?", "command?", "handle_id?", "cursor?", "rows?", "cols?", "input?", "cancel_after_ms?", "path?", "version_id?", "sha256?", "task_id?", "locale?") {
		return
	}
	if in.Version != 1 || !uuid.MatchString(in.Bot) || !in.BoxAction.Valid() {
		reject(w, 422, "invalid_box_action")
		return
	}
	if c.boxes.draining && in.Action != "destroy" && in.Action != "poll" && in.Action != "kill" {
		reject(w, 503, "box_draining")
		return
	}
	if (in.Action == "mount" || in.Action == "save") && c.volume == nil {
		reject(w, 503, "volume_unconfigured")
		return
	}
	var id string
	if err := c.db.QueryRow(r.Context(), "select app.box_submit($1,$2,$3,$4,$5)::text", token, in.Bot, r.Header.Get("Idempotency-Key"), in.BoxAction, c.policy.Queue).Scan(&id); err != nil {
		failure(w, err)
		return
	}
	select {
	case c.wake <- struct{}{}:
	default:
	}
	reply(w, 202, map[string]any{"version": 1, "effect_id": id, "status_url": "/api/boxes/" + id})
}

type boxDispatch struct {
	Refs                                          []host.BoxAction
	Tenant, Resource, Effect, Operation, Provider string
	Generation, Dispatch, Policy, Expires         int64
	Request                                       host.BoxAction
	Query                                         bool
}

func (e *boxEndpoint) send(ctx context.Context, job boxDispatch, data []byte) (host.BoxResponse, error) {
	var result host.BoxResponse
	body := host.BoxBody{Refs: job.Refs, Action: job.Request, Provider: job.Provider, Query: job.Query, Bytes: data}
	p := host.Permit{Scope: host.Scope{Tenant: job.Tenant, Resource: job.Resource, Policy: job.Policy, Generation: job.Generation, Dispatch: job.Dispatch},
		Effect: job.Effect, Operation: job.Operation, Issued: time.Now().Unix(), Expires: job.Expires, Boot: e.boot, BodyHash: body.Hash()}
	if !p.ValidTarget() || !job.Request.Valid() || p.Expires <= p.Issued {
		return result, errors.New("invalid_box_dispatch")
	}
	sig := ed25519.Sign(e.identity.PrivateKey.(ed25519.PrivateKey), p.Message())
	raw, err := json.Marshal(host.BoxRequest{Request: host.Request{Permit: p, Signature: sig}, Body: body})
	if err != nil {
		return result, err
	}
	req, err := http.NewRequestWithContext(ctx, "POST", "https://"+e.address+host.BoxOperations, bytes.NewReader(raw))
	if err != nil {
		return result, err
	}
	req.Host = host.NodeName
	req.Header.Set("Content-Type", "application/json")
	stdio := job.Request.Action == "stdio" && !job.Query
	if stdio {
		req.Header.Set("Connection", "Upgrade")
		req.Header.Set("Upgrade", "hisuda-stdio")
	}
	resp, err := e.client.Do(req)
	if err != nil {
		return result, errors.New("host_unconfirmed")
	}
	defer resp.Body.Close()
	if stdio {
		pipe, ok := resp.Body.(io.ReadWriteCloser)
		if !ok || resp.StatusCode != 101 {
			return result, errors.New("stdio_unavailable")
		}
		digest, value, callErr := callStdio(ctx, job, pipe)
		job.Query = true
		// 关闭管道后只查原键，收到进程退出证据才释放占用。
		for ctx.Err() == nil {
			proof, err := e.send(ctx, job, nil)
			if err == nil && proof.Result.Reason == "stdio_closed" {
				if callErr != nil {
					return proof, nil
				}
				proof.Outcome = "succeeded"
				proof.Result = host.BoxResult{SHA: digest, Class: value}
				return proof, nil
			}
			time.Sleep(60 * time.Millisecond)
		}
		return result, ctx.Err()
	}
	raw, err = io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if err != nil || resp.StatusCode != 200 || json.Unmarshal(raw, &result) != nil || result.Effect != job.Effect || result.Operation != job.Operation ||
		result.Outcome != "succeeded" && result.Outcome != "failed" {
		return host.BoxResponse{}, errors.New("box_receipt_unconfirmed")
	}
	return result, nil
}

// 开始事务已经提交。网络 I/O 不占用 PG 连接或模型名额。
func (c *customers) runBox(ctx context.Context, job boxDispatch, worker any) error {
	if job.Effect == "" {
		return nil
	}
	deadline, cancel := context.WithDeadline(ctx, time.Unix(job.Expires, 0))
	defer cancel()
	var data []byte
	var err error
	var res host.BoxResponse
	rejectFile := func(reason string) {
		res = host.BoxResponse{Outcome: "failed", Provider: job.Provider, Result: host.BoxResult{Reason: reason}}
	}
	// 停旧箱前逐项核对共享卷。缺块不触发替换，也不从旧盘反向补写。
	if !job.Query && (job.Request.Checkpoint() || job.Request.Replace()) {
		for _, ref := range job.Refs {
			if !ref.Valid() || ref.Action != "mount" || !c.checkBoxBlock(deadline, ref) {
				rejectFile("source_unavailable")
				break
			}
		}
	}
	if job.Request.Script() && !job.Query {
		data, err = c.skillScript(deadline, job, worker)
		if err != nil {
			rejectFile("script_unavailable")
			err = nil
		}
	}
	if job.Request.Action == "mount" && !job.Query {
		// 此时尚未送出 Host 请求，源版本不可用不应锁死回收。
		data, err = c.boxSource(deadline, job, worker)
		if err != nil {
			rejectFile("source_unavailable")
			err = nil
		}
	}
	if res.Outcome == "" {
		res, err = c.boxes.send(deadline, job, data)
	}
	if err == nil && res.Outcome == "succeeded" && job.Request.Action == "save" {
		err = c.boxOutput(deadline, job, worker, &res)
		if errors.Is(err, errUnsafeOutput) {
			rejectFile("output_rejected")
			err = nil
		}
	}
	if err != nil {
		if job.Query {
			return errors.New("box_query_unconfirmed")
		}
		res = host.BoxResponse{Outcome: "unknown", Provider: job.Provider}
	}
	var ok bool
	if e := c.worker.QueryRow(ctx, `select app.finish_box($1,$2,$3,$4,$5,$6,$7,$8)`, job.Effect, worker, job.Dispatch, job.Resource, job.Generation, res.Provider, res.Outcome, res.Result).Scan(&ok); e != nil || !ok {
		return errors.New("box_result_unconfirmed")
	}
	return err
}
