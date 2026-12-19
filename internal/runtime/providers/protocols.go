package providers

import (
	"bytes"
	"context"
	"encoding/json"
	"image/png"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

// 每个用途独立登记，兼容协议不继承模型能力。窗口按实际编码字节保守预留。
type ProtocolProfile struct {
	Provider, Endpoint, Account, Model, Version, Purpose string
	WindowBytes, MaxOutput                               int
	Stream, Tools, Meter, Cancel, Frames                 bool
	Authorize                                            func(runtime.ModelSpec) bool
	Observe                                              func(runtime.ModelSpec, runtime.Usage)
	Sky                                                  *SkydiveProfile
}

// 高级入口只接受专用会话已授权的本次观测，不从聊天消息提取控制参数。
type SkydiveProfile struct {
	Device     string
	Epoch      int64
	Continuous bool
	// 专用测试价卡按输入和输出总量占用。断流未获用量时不释放。
	InputLimit, SessionLimit int
	Check                    func(runtime.ModelSpec) SkyGrant
}
type SkyGrant struct {
	Device, Root, Account                     string
	Epoch                                     int64
	Entitled, Enabled, Consent, View, Control bool
	Remaining                                 int
	Expires                                   time.Time
}

type Protocols struct {
	profiles map[string]ProtocolProfile
	started  sync.Map
	skyMu    sync.Mutex
	skyUsage map[skySession]skyUsage
}

type skySession struct {
	account, root, device string
	epoch                 int64
}
type skyUsage struct {
	sequence int64
	tokens   int
}

// 同一设备代次只接受更新的画面，普通请求永不触碰专用会话用量。
func (p *Protocols) reserveSky(v ProtocolProfile, s runtime.ModelSpec) (func(runtime.Usage), error) {
	k := skySession{v.Account, s.RootID, v.Sky.Device, v.Sky.Epoch}
	hold := v.Sky.InputLimit + s.OutputLimit
	p.skyMu.Lock()
	defer p.skyMu.Unlock()
	u := p.skyUsage[k]
	if u.sequence >= s.Observation.Sequence || s.Observation.Continuous && u.sequence == 0 {
		return nil, modelError("stale_observation")
	}
	if hold > v.Sky.SessionLimit-u.tokens {
		return nil, modelError("skydive_budget_exhausted")
	}
	u.sequence = s.Observation.Sequence
	u.tokens += hold
	p.skyUsage[k] = u
	return func(usage runtime.Usage) {
		if usage.State != "confirmed" || usage.Input <= 0 || usage.Input > v.Sky.InputLimit || usage.Output <= 0 || usage.Output > s.OutputLimit {
			return
		}
		p.skyMu.Lock()
		defer p.skyMu.Unlock()
		actual := p.skyUsage[k]
		actual.tokens += usage.Input + usage.Output - hold
		p.skyUsage[k] = actual
	}, nil
}

func NewIsolatedProtocols(profiles ...ProtocolProfile) (*Protocols, error) {
	p := &Protocols{profiles: map[string]ProtocolProfile{}, skyUsage: map[skySession]skyUsage{}}
	for _, v := range profiles {
		u, e := url.Parse(v.Endpoint)
		// 仅固定回环地址，不走代理、重定向、密钥或线上端点。
		if e != nil || u.Scheme != "http" || !net.ParseIP(u.Hostname()).IsLoopback() || u.Port() == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" ||
			v.Model == "" || v.Account == "" || v.Version == "" || v.Authorize == nil || v.Observe == nil || v.WindowBytes <= 0 || v.MaxOutput <= 0 ||
			!v.Stream || !v.Meter || !v.Cancel || (v.Purpose == "skydive") != (v.Sky != nil) {
			return nil, modelError("invalid_profile")
		}
		switch v.Provider {
		case "openai-chat", "openai-responses", "anthropic", "gemini", "deepseek", "kimi", "qwen", "hunyuan":
		default:
			return nil, modelError("unsupported_protocol")
		}
		switch v.Purpose {
		case "chat", "dm.reply", "work", "dm.summary", "child.inspect", "room.reply":
		case "skydive":
			if v.Sky.Device == "" || v.Sky.Epoch < 1 || v.Sky.Check == nil || v.Tools || v.Frames || v.Provider != "openai-chat" ||
				v.Sky.InputLimit < 1 || v.Sky.SessionLimit <= v.Sky.InputLimit || v.MaxOutput > v.Sky.SessionLimit-v.Sky.InputLimit {
				return nil, modelError("invalid_skydive")
			}
			sky := *v.Sky
			v.Sky = &sky
		default:
			return nil, modelError("unsupported_purpose")
		}
		for _, old := range p.profiles {
			if (v.Sky != nil) != (old.Sky != nil) && (v.Account == old.Account || v.Version == old.Version || v.Endpoint == old.Endpoint) {
				return nil, modelError("shared_skydive_profile")
			}
		}
		key := v.Purpose + "/" + v.Version
		if _, ok := p.profiles[key]; ok {
			return nil, modelError("duplicate_profile")
		}
		p.profiles[key] = v
	}
	return p, nil
}

func (v ProtocolProfile) allowed(s runtime.ModelSpec) bool {
	if !v.Authorize(s) {
		return false
	}
	if v.Sky == nil {
		return true
	}
	g := v.Sky.Check(s)
	return g.Root == s.RootID && g.Account == s.Account && g.Device == v.Sky.Device && g.Epoch == v.Sky.Epoch && g.Entitled && g.Enabled && g.Consent && g.View && g.Control &&
		g.Remaining >= v.Sky.InputLimit+s.OutputLimit && time.Now().Before(g.Expires)
}

func (p *Protocols) prepare(s runtime.ModelSpec) (v ProtocolProfile, body []byte, err error) {
	v, ok := p.profiles[s.Purpose+"/"+s.ModelConfigVersion]
	if !ok || s.Purpose != v.Purpose || s.ModelRef != v.Model || s.Account != v.Account || s.ModelConfigVersion != v.Version {
		return v, nil, modelError("model_unavailable")
	}
	if s.RequestID == "" || s.RootID == "" || s.RunID == "" || s.SourceSnapshotRef == "" || len(s.InputIDs) == 0 || len(s.Messages) == 0 || s.OutputLimit < 1 ||
		s.OutputLimit > v.MaxOutput || !s.Deadline.After(time.Now()) || s.ResponseSchema != "" && (s.OutputMode != "publish_frames" || s.ResponseSchema != s.RequestID) {
		return v, nil, modelError("invalid_permit")
	}
	if !v.allowed(s) {
		return v, nil, modelError("revoked")
	}
	n := len(s.ToolSpecs)
	if n > 1 || n > 0 && !v.Tools {
		return v, nil, modelError("tools_disabled")
	}
	for _, m := range s.Messages {
		if (m.Role != "user" && m.Role != "system" && m.Role != "assistant") || m.Call != (runtime.ToolCall{}) || m.ToolCallID != "" {
			return v, nil, modelError("invalid_message")
		}
	}
	if s.Purpose != "skydive" && s.Observation != nil {
		return v, nil, modelError("skydive_required")
	}
	switch s.Purpose {
	case "dm.reply", "chat":
		if s.AudienceScopeRef == "" || s.ReleaseManifestRef == "" || s.RequestSourceManifestRef == "" ||
			(s.OutputMode != "publish_complete" && s.OutputMode != "publish_frames" && s.OutputMode != "context.compact") ||
			s.OutputMode == "publish_frames" && !v.Frames || s.OutputMode == "publish_complete" && n != 1 || s.OutputMode == "context.compact" && n != 0 ||
			n == 1 && !approvedChatTool(s.ToolSpecs[0], s.AudienceScopeRef) {
			return v, nil, modelError("invalid_chat_scope")
		}
	case "room.reply":
		if n != 0 || s.OutputMode != "text" || s.AudienceScopeRef == "" || s.ReleaseManifestRef == "" || len(s.Messages) != 1 || s.Messages[0].Role != "user" {
			return v, nil, modelError("invalid_room_scope")
		}
	case "work", "child.inspect", "dm.summary":
		if s.OutputMode != "text" || len(s.InputIDs) != 1 || len(s.Messages) != 2 || s.Messages[0].Role != "system" || s.Messages[1].Role != "user" ||
			s.Purpose == "child.inspect" && s.OutputLimit > 128 {
			return v, nil, modelError("invalid_worker_scope")
		}
		if n == 1 {
			want, ok := runtime.WorkSpec(s.Purpose, s.ToolSpecs[0].Name)
			if !ok || want != s.ToolSpecs[0] {
				return v, nil, modelError("invalid_catalog")
			}
		}
	case "skydive":
		o := s.Observation
		if s.OutputMode != "text" || n != 0 || o == nil || o.Device != v.Sky.Device || o.Epoch != v.Sky.Epoch || o.Sequence < 1 || len(o.PNG) > 1<<20 ||
			o.Continuous && !v.Sky.Continuous || len(s.Messages) != 1 || s.Messages[0].Role != "user" {
			return v, nil, modelError("invalid_skydive")
		}
		shape, e := png.DecodeConfig(bytes.NewReader(o.PNG))
		if e != nil || shape.Width > 2048 || shape.Height > 2048 {
			return v, nil, modelError("invalid_frame")
		}
		if _, e = png.Decode(bytes.NewReader(o.PNG)); e != nil {
			return v, nil, modelError("invalid_frame")
		}
	}
	body, err = protocolBody(v, s)
	if err != nil {
		return v, nil, err
	}
	if len(body) > v.WindowBytes || s.OutputLimit > (v.WindowBytes-len(body))/4 {
		return v, nil, modelError("context_capacity_exceeded")
	}
	return v, body, nil
}

func (p *Protocols) ValidateModel(s runtime.ModelSpec) error { _, _, err := p.prepare(s); return err }
func (p *Protocols) Complete(ctx context.Context, r *runtime.ModelRequest) (runtime.ModelReply, error) {
	end, err := p.Stream(ctx, r, nil)
	return end.ModelReply, err
}
func (p *Protocols) Stream(ctx context.Context, r *runtime.ModelRequest, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
	s, err := r.ClaimDispatch()
	if err != nil {
		return runtime.ModelEnd{}, err
	}
	return p.send(ctx, s, emit)
}

func (p *Protocols) send(parent context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) (end runtime.ModelEnd, err error) {
	v, body, err := p.prepare(s)
	if err != nil {
		return end, err
	}
	ctx, cancel := context.WithDeadline(parent, s.Deadline)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, "POST", v.Endpoint, bytes.NewReader(body))
	if err != nil {
		return end, modelError("invalid_endpoint")
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "text/event-stream")
	if v.Provider == "anthropic" {
		req.Header.Set("anthropic-version", "2023-06-01")
	}
	check := func() error {
		if ctx.Err() != nil {
			return transportError(ctx, ctx.Err())
		}
		if !v.allowed(s) {
			return modelError("revoked")
		}
		return nil
	}
	if err = check(); err != nil {
		return end, err
	}
	// PG Effect 跨重启保留派发代次。进程内的相同键即使遇到半截流也不重发。
	if _, exists := p.started.LoadOrStore(s.RequestID, true); exists {
		return end, modelError("already_dispatched")
	}
	if v.Sky != nil {
		settle, e := p.reserveSky(v, s)
		if e != nil {
			return end, e
		}
		defer func() { settle(end.Usage) }()
	}
	end.RequestID, end.Model, end.State, end.Usage.State = s.RequestID, s.ModelRef, "failed", "unknown"
	defer func() {
		if err != nil {
			end.Call = runtime.ToolCall{}
			end.Text = ""
			end.State = "failed"
			if reason := runtime.TerminationReasonOf(err); reason != runtime.TerminationNone {
				end.State = "canceled"
				end.Termination = reason
			}
		}
		// 用量回执只需请求、用途和档案标识，不携带画面或提示词。
		s.Messages = nil
		s.ToolSpecs = nil
		s.Observation = nil
		v.Observe(s, end.Usage)
	}()
	tr := &http.Transport{DisableKeepAlives: true, DisableCompression: true, MaxResponseHeaderBytes: 16384}
	res, e := tr.RoundTrip(req)
	if e != nil {
		return end, transportError(ctx, e)
	}
	in, e := responseBody(res, true, &end.ModelReply)
	if e != nil {
		return end, e
	}
	defer in.Close()
	if end.ProviderRequestID == "" {
		return end, modelError("missing_request_id")
	}
	sink := func(d runtime.ModelDelta) error {
		if e := check(); e != nil {
			return e
		}
		if emit != nil {
			return emit(d)
		}
		return nil
	}
	if v.Provider == "openai-responses" {
		err = DecodeResponses(ctx, in, &end, sink)
	} else {
		err = readProtocol(in, v.Provider, &end, sink)
	}
	if e := check(); e != nil {
		return end, e
	}
	if err != nil {
		return end, err
	}
	if end.Usage.State != "confirmed" || end.Usage.Input <= 0 || end.Usage.Output <= 0 || end.Usage.Output > s.OutputLimit || v.Sky != nil && end.Usage.Input > v.Sky.InputLimit {
		return end, modelError("usage_unconfirmed")
	}
	if end.FinishReason == "tool_calls" {
		if len(s.ToolSpecs) != 1 || end.Call.Name != s.ToolSpecs[0].Name || end.Call.ID == "" || !json.Valid([]byte(end.Call.Arguments)) || strings.TrimSpace(end.Text) != "" {
			return end, modelError("unauthorized_tool")
		}
	} else if s.OutputMode == "publish_complete" || end.FinishReason != "stop" || end.Text == "" {
		return end, modelError("invalid_terminal_response")
	}
	end.State = "completed"
	return end, nil
}
