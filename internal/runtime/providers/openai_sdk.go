package providers

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"sync/atomic"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/openai/openai-go/v3"
	"github.com/openai/openai-go/v3/option"
	"github.com/openai/openai-go/v3/responses"
)

// Only the catalog entry priced by app.reserve_model is enabled in this domain.
// A zero profile disables the role, even if another role uses the same model.
type SDKProfile struct {
	Account, Model, Version string
}

func DevSDKProfile() SDKProfile {
	return SDKProfile{runtime.DevAccount(os.Getenv(runtime.DevKey)), runtime.DevModel, runtime.DevVersion}
}

type OpenAISDK struct {
	Chat, Work, Inspection SDKProfile
	transport              http.RoundTripper // package tests only, never sourced from model input
}

var _ runtime.ModelInterface = OpenAISDK{}

func (m OpenAISDK) ValidateModel(s runtime.ModelSpec) error {
	_, err := m.authorize(s)
	return err
}

// Validate both before reservation and at the point of use. The transport
// cannot request a broader tool catalog, infer a role or choose another payer.
func (m OpenAISDK) authorize(s runtime.ModelSpec) (string, error) {
	if s.RequestID == "" || s.RootID == "" || s.RunID == "" || len(s.InputIDs) == 0 ||
		s.SourceSnapshotRef == "" || s.Deadline.IsZero() || len(s.Messages) == 0 {
		return "", modelError("invalid_permit")
	}
	version := runtime.DevVersion
	tools := len(s.ToolSpecs)
	limit := 512
	profile := m.Chat
	switch s.Purpose {
	case "dev_chat":
		if tools != 0 || s.OutputMode != "text" {
			return "", modelError("tools_disabled")
		}
	case "dm.reply":
		if s.AudienceScopeRef == "" || s.ReleaseManifestRef == "" || s.RequestSourceManifestRef == "" {
			return "", modelError("invalid_audience")
		}
		switch s.OutputMode {
		case "context.compact":
			if tools != 0 {
				return "", modelError("tools_disabled")
			}
		case "publish_frames", "publish_complete":
			if tools == 0 && s.OutputMode == "publish_frames" {
				break
			}
			if tools != 1 || !approvedChatTool(s.ToolSpecs[0], s.AudienceScopeRef) {
				return "", modelError("invalid_catalog")
			}
			version += "+responses-send-v1"
			if _, err := encodeResponses(s); err != nil {
				return "", err
			}
		default:
			return "", modelError("unsupported_output_mode")
		}
	case "work", "dm.summary", "child.inspect":
		// Existing worker reads execute under child.read. Only the resulting
		// authorized evidence can enter text generation. No private history.
		if tools != 0 || s.OutputMode != "text" || len(s.InputIDs) != 1 || len(s.Messages) != 2 ||
			s.Messages[0].Role != "system" || s.Messages[1].Role != "user" {
			return "", modelError("invalid_worker_scope")
		}
		switch s.Purpose {
		case "work":
			profile = m.Work
			if s.OutputLimit == 1536 {
				limit = 1536
			}
		case "child.inspect":
			// The existing inspection transaction alone interprets a possible
			// Stop decision and checks its target. No executable SDK tools.
			profile, limit = m.Inspection, 128
		}
	default:
		// Includes Skydive. No verified advanced profile or fallback.
		return "", modelError("unsupported_purpose")
	}
	if profile.Model != runtime.DevModel || profile.Version != runtime.DevVersion ||
		s.ModelRef != profile.Model || s.ModelConfigVersion != version || s.OutputLimit != limit {
		return "", modelError("model_unavailable")
	}
	for _, msg := range s.Messages {
		if (msg.Role != "user" && msg.Role != "assistant" && msg.Role != "system") ||
			msg.Call != (runtime.ToolCall{}) || msg.ToolCallID != "" {
			return "", modelError("invalid_message")
		}
	}
	key := strings.TrimSpace(os.Getenv(runtime.DevKey))
	if key == "" {
		return "", modelError("missing_test_key")
	}
	if profile.Account != s.Account || runtime.DevAccount(key) != s.Account {
		return "", modelError("account_changed")
	}
	return key, nil
}

func approvedChatTool(t runtime.ToolSpec, audience string) bool {
	if t.Version != "1" || t.Executor != "product" || t.Target != audience ||
		!json.Valid([]byte(t.InputSchema)) || t.SchemaDigest != fmt.Sprintf("%x", sha256.Sum256([]byte(t.InputSchema))) {
		return false
	}
	return (t.Name == "SendMessage" && t.Scope == "dm.reply" && t.SideEffectClass == "publish") ||
		(t.Name == "TaskAction" && t.Scope == "chat" && t.SideEffectClass == "control")
}

func (m OpenAISDK) Complete(ctx context.Context, req *runtime.ModelRequest) (runtime.ModelReply, error) {
	end, err := m.invoke(ctx, req, nil)
	return end.ModelReply, err
}

func (m OpenAISDK) Stream(ctx context.Context, req *runtime.ModelRequest, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
	if emit == nil {
		return runtime.ModelEnd{State: "failed"}, modelError("missing_sink")
	}
	return m.invoke(ctx, req, emit)
}

func (m OpenAISDK) invoke(parent context.Context, req *runtime.ModelRequest, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
	s, err := req.ClaimDispatch()
	if err != nil {
		return runtime.ModelEnd{State: "failed", ModelReply: runtime.ModelReply{Usage: runtime.Usage{State: "unknown"}}}, err
	}
	return m.call(parent, s, emit)
}

func (m OpenAISDK) call(parent context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) (end runtime.ModelEnd, err error) {
	end.State, end.Usage.State = "failed", "unknown"
	end.RequestID, end.Model = s.RequestID, s.ModelRef
	ctx, cancel := context.WithDeadline(parent, s.Deadline)
	defer cancel()
	defer finishRequest(ctx, &end, &err)
	if ctx.Err() != nil {
		return end, transportError(ctx, ctx.Err())
	}
	key, err := m.authorize(s)
	if err != nil {
		return end, err
	}
	body, err := m.send(ctx, s, key, emit != nil, &end.ModelReply)
	if err != nil {
		return end, err
	}
	defer body.Close()
	switch {
	case len(s.ToolSpecs) != 0:
		err = DecodeResponses(ctx, body, &end, emit)
		if err == nil && (end.Call.Name != "" && end.Call.Name != s.ToolSpecs[0].Name ||
			s.OutputMode == "publish_complete" && end.Call.Name == "") {
			end.Call = runtime.ToolCall{}
			err = modelError("unexpected_tool")
		}
	case emit != nil:
		err = sdkStream(ctx, body, &end, emit)
	default:
		err = decodeReply(ctx, body, &end.ModelReply)
		if err == nil && !matchesModel(s.ModelRef, end.Model) {
			err = modelError("model_mismatch")
		}
	}
	if err == nil && (end.Usage.State != "confirmed" || end.ProviderRequestID == "") {
		err = modelError("usage_unknown")
	}
	if err == nil {
		end.State = "completed"
	} else if end.State == "completed" {
		end.State = "failed"
	}
	return end, err
}

// Exactly one HTTP write is permitted. Do not let an SDK redirect, replay,
// or buffer an arbitrarily large error body containing user data.
type sdkHTTP struct {
	next   http.RoundTripper
	target string
	sent   atomic.Bool
}

func (h *sdkHTTP) Do(req *http.Request) (*http.Response, error) {
	if req.Method != http.MethodPost || req.URL.String() != h.target || !h.sent.CompareAndSwap(false, true) {
		return nil, modelError("invalid_sdk_request")
	}
	req.GetBody = nil
	resp, err := h.next.RoundTrip(req)
	if err == nil && resp.StatusCode != http.StatusOK {
		resp.Body.Close()
		resp.Body = http.NoBody
	}
	return resp, err
}

func (m OpenAISDK) send(ctx context.Context, s runtime.ModelSpec, key string, stream bool, reply *runtime.ModelReply) (io.ReadCloser, error) {
	h := &sdkHTTP{next: m.transport, target: endpoint}
	if h.next == nil {
		h.next = singleTransport()
	}
	// Construct services directly. No ambient organization, project, key or
	// base URL. Read the raw response to enforce our SSE terminal contract.
	var raw *http.Response
	opts := []option.RequestOption{
		option.WithBaseURL("https://api.openai.com/v1/"), option.WithAPIKey(key),
		option.WithMaxRetries(0), option.WithHTTPClient(h),
		option.WithHeader("X-Client-Request-Id", s.RequestID), option.WithResponseBodyInto(&raw),
	}
	var err error
	if len(s.ToolSpecs) != 0 {
		h.target, stream = responsesEndpoint, true
		payload, e := encodeResponses(s)
		if e != nil {
			return nil, e
		}
		service := responses.NewResponseService(opts...)
		_, err = service.New(ctx, responses.ResponseNewParams{}, option.WithRequestBody("application/json", payload))
	} else {
		params := openai.ChatCompletionNewParams{Model: s.ModelRef, Store: openai.Bool(false),
			ReasoningEffort: "low", MaxCompletionTokens: openai.Int(int64(s.OutputLimit))}
		for _, msg := range s.Messages {
			var part openai.ChatCompletionMessageParamUnion
			switch msg.Role {
			case "system":
				part = openai.SystemMessage(msg.Content)
			case "user":
				part = openai.UserMessage(msg.Content)
			case "assistant":
				part = openai.AssistantMessage(msg.Content)
			default:
				return nil, modelError("invalid_message")
			}
			params.Messages = append(params.Messages, part)
		}
		if stream {
			params.StreamOptions.IncludeUsage = openai.Bool(true)
			opts = append(opts, option.WithJSONSet("stream", true))
		}
		service := openai.NewChatCompletionService(opts...)
		_, err = service.New(ctx, params)
	}
	if raw == nil {
		return nil, transportError(ctx, err)
	}
	if err != nil && raw.StatusCode == http.StatusOK {
		raw.Body.Close()
		return nil, transportError(ctx, err)
	}
	return responseBody(raw, stream, reply)
}

func matchesModel(want, got string) bool {
	return got == want || strings.HasPrefix(got, want+"-")
}

// The SDK reconstructs a typed completion from deltas. Also require the
// original decoder's exact [DONE], timing, choice and native usage checks.
func sdkStream(ctx context.Context, body io.Reader, end *runtime.ModelEnd, emit func(runtime.ModelDelta) error) error {
	var acc openai.ChatCompletionAccumulator
	want := end.Model
	observed := false
	err := decodeChatStream(ctx, body, end, emit, func(event string, c chatChunk) error {
		if !matchesModel(want, c.Model) {
			return modelError("model_mismatch")
		}
		if c.Usage != nil {
			if observed || len(c.Choices) != 0 || end.FinishReason == "" {
				end.Usage = runtime.Usage{State: "unknown"}
				return modelError("invalid_usage")
			}
			observed = true
		}
		var chunk openai.ChatCompletionChunk
		if json.Unmarshal([]byte(event), &chunk) != nil {
			return modelError("invalid_sdk_chunk")
		}
		for _, choice := range chunk.Choices {
			if role := choice.Delta.Role; role != "" && role != "assistant" {
				return modelError("invalid_role")
			}
		}
		if !acc.AddChunk(chunk) {
			return modelError("invalid_sdk_chunk")
		}
		return nil
	})
	if err != nil {
		return err
	}
	if len(acc.Choices) != 1 || acc.ID != end.CompletionID ||
		acc.Choices[0].Message.Content != end.Text || acc.Choices[0].FinishReason != end.FinishReason {
		return modelError("sdk_completion_mismatch")
	}
	return nil
}
