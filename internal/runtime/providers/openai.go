package providers

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"os"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

type OpenAI struct{}

const (
	endpoint          = "https://api.openai.com/v1/chat/completions"
	responsesEndpoint = "https://api.openai.com/v1/responses"
)

type chatBody struct {
	Model     string            `json:"model"`
	Messages  []runtime.Message `json:"messages"`
	Reasoning string            `json:"reasoning_effort"`
	Limit     int               `json:"max_completion_tokens"`
	Store     bool              `json:"store"`
	Stream    bool              `json:"stream,omitempty"`
	Options   *streamOptions    `json:"stream_options,omitempty"`
}

type streamOptions struct {
	IncludeUsage bool `json:"include_usage"`
}

type tokenCounts struct {
	Prompt     *int         `json:"prompt_tokens"`
	Completion *int         `json:"completion_tokens"`
	Details    inputDetails `json:"prompt_tokens_details"`
}

type inputDetails struct {
	Cached *int `json:"cached_tokens"`
}

func (u *tokenCounts) usage() runtime.Usage {
	if u == nil || u.Prompt == nil || u.Completion == nil || *u.Prompt < 0 || *u.Completion < 0 {
		return runtime.Usage{State: "unknown"}
	}
	usage := runtime.Usage{State: "confirmed", Input: *u.Prompt, Output: *u.Completion}
	if n := u.Details.Cached; n != nil && *n >= 0 && *n <= usage.Input {
		usage.CacheKnown, usage.CachedInput = true, *n
	}
	return usage
}

func modelError(code string) error { return &runtime.ModelError{Code: code} }

func transportError(ctx context.Context, err error) error {
	switch {
	case errors.Is(ctx.Err(), context.Canceled):
		return modelError("canceled")
	case errors.Is(ctx.Err(), context.DeadlineExceeded):
		return modelError("total_timeout")
	}
	var op *net.OpError
	if errors.As(err, &op) && op.Op == "dial" {
		if op.Timeout() {
			return modelError("connect_timeout")
		}
		return modelError("connection_failed")
	}
	var ne net.Error
	if errors.As(err, &ne) && ne.Timeout() {
		return modelError("connect_timeout")
	}
	return modelError("transport_error")
}

func send(ctx context.Context, s runtime.ModelSpec, payload []byte, stream bool, r *runtime.ModelReply) (io.ReadCloser, error) {
	key := strings.TrimSpace(os.Getenv(runtime.DevKey))
	if key == "" {
		return nil, modelError("missing_test_key")
	}
	if s.Account != runtime.DevAccount(key) {
		return nil, modelError("account_changed")
	}
	url := endpoint
	if len(s.ToolSpecs) > 0 {
		url = responsesEndpoint
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(payload))
	if err != nil {
		return nil, modelError("invalid_request")
	}
	req.Header.Set("Authorization", "Bearer "+key)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Client-Request-Id", s.RequestID)
	// One fresh HTTP/1 connection. No redirect, connection reuse or replay.
	req.GetBody = nil
	resp, err := singleTransport().RoundTrip(req)
	if err != nil {
		return nil, transportError(ctx, err)
	}
	return responseBody(resp, stream, r)
}

func singleTransport() *http.Transport {
	var protocols http.Protocols
	protocols.SetHTTP1(true)
	return &http.Transport{
		Protocols: &protocols, DisableKeepAlives: true, Proxy: http.ProxyFromEnvironment,
		DialContext:         (&net.Dialer{Timeout: 8 * time.Second}).DialContext,
		TLSHandshakeTimeout: 8 * time.Second, MaxResponseHeaderBytes: 64 << 10,
	}
}

func responseBody(resp *http.Response, stream bool, r *runtime.ModelReply) (io.ReadCloser, error) {
	r.ProviderRequestID = resp.Header.Get("X-Request-Id")
	if resp.StatusCode == http.StatusOK {
		if stream && !strings.EqualFold(strings.TrimSpace(strings.SplitN(resp.Header.Get("Content-Type"), ";", 2)[0]), "text/event-stream") {
			resp.Body.Close()
			return nil, modelError("not_event_stream")
		}
		return resp.Body, nil
	}
	resp.Body.Close()
	switch resp.StatusCode {
	case 401:
		return nil, modelError("authentication_failed")
	case 403:
		return nil, modelError("forbidden")
	case 429:
		return nil, modelError("rate_limited")
	case 400, 422:
		return nil, modelError("invalid_request")
	case 404:
		return nil, modelError("model_unavailable")
	default:
		return nil, modelError("upstream_error")
	}
}

func (OpenAI) Complete(parent context.Context, req *runtime.ModelRequest) (runtime.ModelReply, error) {
	end, err := call(parent, req, nil)
	return end.ModelReply, err
}

func (OpenAI) Stream(parent context.Context, req *runtime.ModelRequest, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
	if emit == nil {
		return runtime.ModelEnd{State: "failed"}, modelError("missing_sink")
	}
	return call(parent, req, emit)
}

func call(parent context.Context, req *runtime.ModelRequest, emit func(runtime.ModelDelta) error) (end runtime.ModelEnd, err error) {
	end.State = "failed"
	r := &end.ModelReply
	r.Usage.State = "unknown"
	s, err := req.Claim()
	if err != nil {
		return end, err
	}
	r.RequestID, r.Model = s.RequestID, s.ModelRef
	ctx, cancel := context.WithDeadline(parent, s.Deadline)
	defer cancel()
	defer finishRequest(ctx, &end, &err)
	if ctx.Err() != nil {
		return end, transportError(ctx, ctx.Err())
	}
	tools := len(s.ToolSpecs) > 0
	payload, err := encodeRequest(s, emit != nil)
	if err != nil {
		var reason *runtime.ModelError
		if errors.As(err, &reason) {
			return end, reason
		}
		return end, modelError("invalid_request")
	}
	body, err := send(ctx, s, payload, emit != nil || tools, r)
	if err != nil {
		return end, err
	}
	defer body.Close()
	if tools {
		err = DecodeResponses(ctx, body, &end, emit)
	} else if emit != nil {
		err = decodeStream(ctx, body, &end, emit)
	} else {
		err = decodeReply(ctx, body, r)
	}
	return end, err
}

func encodeRequest(s runtime.ModelSpec, stream bool) ([]byte, error) {
	if len(s.ToolSpecs) > 0 {
		return encodeResponses(s)
	}
	b := chatBody{Model: s.ModelRef, Messages: s.Messages, Reasoning: "low", Limit: s.OutputLimit, Stream: stream}
	if stream {
		b.Options = &streamOptions{IncludeUsage: true}
	}
	return json.Marshal(b)
}

func decodeReply(ctx context.Context, body io.Reader, r *runtime.ModelReply) error {
	data, err := io.ReadAll(io.LimitReader(body, 1<<20+1))
	if err != nil {
		return transportError(ctx, err)
	}
	if len(bytes.TrimSpace(data)) == 0 {
		return modelError("empty_response")
	}
	var reply struct {
		ID, Model string
		Choices   []struct {
			Finish  string `json:"finish_reason"`
			Message struct {
				Role, Content, Refusal string
				Tools                  []json.RawMessage `json:"tool_calls"`
				Function               *json.RawMessage  `json:"function_call"`
			}
		}
		Usage *tokenCounts
	}
	if len(data) > 1<<20 || json.Unmarshal(data, &reply) != nil {
		return modelError("invalid_response")
	}
	r.Usage = reply.Usage.usage()
	r.CompletionID = reply.ID
	if len(reply.Choices) == 0 {
		return modelError("empty_response")
	}
	if len(reply.Choices) != 1 || reply.ID == "" || reply.Model == "" {
		return modelError("invalid_response")
	}
	r.Model = reply.Model
	c := reply.Choices[0]
	r.FinishReason = c.Finish
	if c.Message.Role != "" && c.Message.Role != "assistant" {
		return modelError("invalid_role")
	}
	if len(c.Message.Tools) != 0 || c.Message.Function != nil {
		return modelError("tools_disabled")
	}
	if c.Message.Refusal != "" || c.Finish == "content_filter" {
		return modelError("refused")
	}
	if c.Finish != "stop" && c.Finish != "length" {
		return modelError("unexpected_finish")
	}
	if strings.TrimSpace(c.Message.Content) == "" {
		return modelError("empty_response")
	}
	r.Text = c.Message.Content
	return nil
}

// Stamp body reads, not callback completion times. Multiple events may arrive together.
type arrivalReader struct {
	io.Reader
	at    time.Time
	reads int
}

func (r *arrivalReader) Read(p []byte) (int, error) {
	n, err := r.Reader.Read(p)
	if n > 0 {
		r.at = time.Now()
		r.reads++
	}
	return n, err
}

type chatChunk struct {
	ID, Model string
	Error     json.RawMessage
	Usage     *tokenCounts
	Choices   []struct {
		Index  *int
		Finish string `json:"finish_reason"`
		Delta  struct {
			Content, Refusal string
			Tools            json.RawMessage `json:"tool_calls"`
			Function         json.RawMessage `json:"function_call"`
		}
	}
}

// This profile requests exactly one text choice. Reject other indices and tool
// fragments. A synchronous sink applies backpressure without a reader goroutine.
func decodeStream(ctx context.Context, body io.Reader, end *runtime.ModelEnd, emit func(runtime.ModelDelta) error) error {
	return decodeChatStream(ctx, body, end, emit, nil)
}

func decodeChatStream(ctx context.Context, body io.Reader, end *runtime.ModelEnd, emit func(runtime.ModelDelta) error, observe func(string, chatChunk) error) error {
	input := &arrivalReader{Reader: io.LimitReader(body, 1<<20)}
	scan := bufio.NewScanner(input)
	scan.Buffer(make([]byte, 64<<10), 64<<10)
	var data, text strings.Builder
	lastRead := 0
	for scan.Scan() {
		if ctx.Err() != nil {
			return transportError(ctx, ctx.Err())
		}
		line := scan.Text()
		if strings.HasPrefix(line, ":") {
			continue
		}
		if line != "" {
			if !strings.HasPrefix(line, "data:") || data.Len()+len(line) > 64<<10 || !utf8.ValidString(line) {
				return modelError("invalid_event")
			}
			data.WriteString(strings.TrimPrefix(strings.TrimPrefix(line, "data:"), " "))
			data.WriteByte('\n')
			continue
		}
		if data.Len() == 0 {
			continue
		}
		event := strings.TrimSpace(data.String())
		data.Reset()
		if event == "[DONE]" {
			end.Text = text.String()
			switch {
			case end.FinishReason == "":
				end.State = "interrupted"
				return modelError("interrupted")
			case end.FinishReason == "length":
				end.State = "truncated"
				return modelError("truncated")
			case strings.TrimSpace(end.Text) == "":
				return modelError("empty_response")
			case end.TextReads < 2 || end.Last.Sub(end.First) < time.Millisecond:
				return modelError("stream_unverified")
			default:
				end.State = "completed"
				return nil
			}
		}
		var c chatChunk
		if json.Unmarshal([]byte(event), &c) != nil {
			return modelError("invalid_event")
		}
		if len(c.Error) > 0 {
			return modelError("upstream_error")
		}
		if c.ID == "" || c.Model == "" {
			return modelError("invalid_event")
		}
		if end.CompletionID == "" {
			end.CompletionID = c.ID
			end.Model = c.Model
		}
		if c.ID != end.CompletionID || c.Model != end.Model {
			return modelError("item_mismatch")
		}
		if observe != nil {
			if err := observe(event, c); err != nil {
				return err
			}
		}
		if c.Usage != nil {
			end.Usage = c.Usage.usage()
		}
		if len(c.Choices) == 0 && c.Usage != nil && end.FinishReason != "" {
			continue
		}
		if len(c.Choices) != 1 || end.FinishReason != "" {
			return modelError("unexpected_choice")
		}
		choice := c.Choices[0]
		if choice.Index == nil || *choice.Index != 0 {
			return modelError("unexpected_index")
		}
		if choice.Delta.Refusal != "" || choice.Finish == "content_filter" {
			return modelError("refused")
		}
		if len(choice.Delta.Tools) > 0 || len(choice.Delta.Function) > 0 {
			return modelError("tools_disabled")
		}
		switch choice.Finish {
		case "", "stop", "length":
			end.FinishReason = choice.Finish
		default:
			return modelError("unexpected_finish")
		}
		if part := choice.Delta.Content; part != "" {
			if end.Fragments == 0 {
				end.First = input.at
			}
			end.Last = input.at
			if lastRead != input.reads {
				end.TextReads++
				lastRead = input.reads
			}
			end.Fragments++
			text.WriteString(part)
			if err := emit(runtime.ModelDelta{ItemID: c.ID, Index: *choice.Index, Text: part, At: input.at}); err != nil {
				end.State = "interrupted"
				return modelError("sink_error")
			}
		}
	}
	end.State = "interrupted"
	return modelError("interrupted")
}

// Astra tool calls use the stateless Responses wire format. Keep this codec
// separate from Chat Completions and inside the same single-use transport.
type responseTool struct {
	Type        string          `json:"type"`
	Name        string          `json:"name"`
	Description string          `json:"description"`
	Parameters  json.RawMessage `json:"parameters"`
	Strict      bool            `json:"strict"`
}

type responsesBody struct {
	Model     string            `json:"model"`
	Reasoning map[string]string `json:"reasoning"`
	Limit     int               `json:"max_output_tokens"`
	Store     bool              `json:"store"`
	Stream    bool              `json:"stream"`
	Parallel  bool              `json:"parallel_tool_calls"`
	Tools     []responseTool    `json:"tools"`
	Input     []any             `json:"input"`
	Choice    string            `json:"tool_choice"`
}

func encodeResponses(s runtime.ModelSpec) ([]byte, error) {
	if len(s.ToolSpecs) != 1 {
		return nil, modelError("invalid_catalog")
	}
	tool := s.ToolSpecs[0]
	b := responsesBody{Model: s.ModelRef, Limit: s.OutputLimit, Reasoning: map[string]string{"effort": "low"},
		Stream: true, Choice: "auto", Tools: []responseTool{{Type: "function", Name: tool.Name, Description: tool.Description, Parameters: json.RawMessage(tool.InputSchema), Strict: tool.Name != "UpdateTaskPlan"}}}
	// 非分帧回复只能走本轮唯一的消息工具。正文、反应和操作均需经过发布核验。
	if (tool.Name == "TaskAction" || tool.Name == "SendMessage") && s.OutputMode == "publish_complete" {
		b.Choice = "required"
	}
	if s.OutputMode == "tool_result_answer" {
		b.Choice = "none"
	}
	for i, m := range s.Messages {
		switch {
		case m.Call.ID != "":
			c := m.Call
			if m.Role != "assistant" || i+1 >= len(s.Messages) || s.Messages[i+1].Role != "tool" || s.Messages[i+1].ToolCallID != c.ID {
				return nil, modelError("unpaired_call")
			}
			if c.Continuation != "" {
				if i != len(s.Messages)-2 || b.Choice != "none" {
					return nil, modelError("invalid_continuation")
				}
				b.Input = append(b.Input, map[string]any{"type": "reasoning", "summary": []string{}, "encrypted_content": c.Continuation})
			}
			b.Input = append(b.Input, map[string]string{"type": "function_call", "call_id": c.ID, "name": c.Name, "arguments": c.Arguments})
		case m.Role == "tool":
			if i == 0 || m.ToolCallID == "" || s.Messages[i-1].Call.ID != m.ToolCallID {
				return nil, modelError("unpaired_result")
			}
			b.Input = append(b.Input, map[string]string{"type": "function_call_output", "call_id": m.ToolCallID, "output": m.Content})
		default:
			b.Input = append(b.Input, m)
		}
	}
	payload, err := json.Marshal(b)
	if len(payload) > 32<<10 {
		return nil, modelError("context_capacity_exceeded")
	}
	return payload, err
}

type outputItem struct {
	Type, ID, Status, Name, Arguments, Role string
	CallID                                  string `json:"call_id"`
	Encrypted                               string `json:"encrypted_content"`
	Content                                 []struct{ Type, Text string }
}

type responseEvent struct {
	Type, Delta, Arguments, Text string
	ResponseID                   string `json:"response_id"`
	ItemID                       string `json:"item_id"`
	Index                        *int   `json:"output_index"`
	ContentIndex                 *int   `json:"content_index"`
	Item                         outputItem
	Response                     struct {
		ID, Model, Status string
		Error             *json.RawMessage
		Incomplete        *json.RawMessage `json:"incomplete_details"`
		Output            []outputItem
		Usage             struct {
			Input   *int         `json:"input_tokens"`
			Output  *int         `json:"output_tokens"`
			Details inputDetails `json:"input_tokens_details"`
		}
	}
}

// Accept at most one optional reasoning item followed by a single call or
// message. The terminal item and response must both agree with the deltas.
type responseStream struct {
	end                 *runtime.ModelEnd
	emit                func(runtime.ModelDelta) error
	item                outputItem
	index               int
	reasoningID         string
	delta               strings.Builder
	lastRead, parts     int
	partsDone, itemDone bool
}

// DecodeResponses 仅解析给定的响应流。完成项必须再与正常终止事件逐项比对。
func DecodeResponses(ctx context.Context, body io.Reader, end *runtime.ModelEnd, emit func(runtime.ModelDelta) error) error {
	state := responseStream{end: end, emit: emit}
	in := &arrivalReader{Reader: io.LimitReader(body, 1<<20)}
	scan := bufio.NewScanner(in)
	scan.Buffer(make([]byte, 64<<10), 64<<10)
	var data strings.Builder
	var name string
	for scan.Scan() {
		if ctx.Err() != nil {
			return transportError(ctx, ctx.Err())
		}
		line := scan.Text()
		if strings.HasPrefix(line, ":") {
			continue
		}
		if strings.HasPrefix(line, "event:") && name == "" {
			name = strings.TrimSpace(line[6:])
			continue
		}
		if line != "" {
			if !strings.HasPrefix(line, "data:") || data.Len()+len(line) > 64<<10 || !utf8.ValidString(line) {
				return modelError("invalid_event")
			}
			data.WriteString(strings.TrimPrefix(line[5:], " "))
			data.WriteByte('\n')
			continue
		}
		if data.Len() == 0 {
			name = ""
			continue
		}
		var event responseEvent
		if json.Unmarshal([]byte(data.String()), &event) != nil || (name != "" && name != event.Type) {
			return modelError("invalid_event")
		}
		data.Reset()
		name = ""
		if err := state.consume(event, in); err != nil {
			return err
		}
		if event.Type == "response.completed" {
			return nil
		}
	}
	end.State = "interrupted"
	return modelError("interrupted")
}

func (s *responseStream) consume(e responseEvent, in *arrivalReader) error {
	end := s.end
	r := e.Response
	if e.Type == "error" {
		return modelError("upstream_error")
	}
	if e.Type == "response.created" {
		if end.CompletionID != "" || r.ID == "" || r.Model == "" || (end.Model != "" && r.Model != end.Model && !strings.HasPrefix(r.Model, end.Model+"-")) {
			return modelError("invalid_response_start")
		}
		end.CompletionID, end.Model = r.ID, r.Model
		return nil
	}
	if end.CompletionID == "" || (e.ResponseID != "" && e.ResponseID != end.CompletionID) || (r.ID != "" && (r.ID != end.CompletionID || r.Model != end.Model)) {
		return modelError("response_mismatch")
	}
	switch e.Type {
	case "response.in_progress", "response.queued":
		return nil
	case "response.failed", "response.incomplete", "response.completed":
		end.Usage = (&tokenCounts{Prompt: r.Usage.Input, Completion: r.Usage.Output, Details: r.Usage.Details}).usage()
		if e.Type == "response.incomplete" {
			end.State = "truncated"
			return modelError("truncated")
		}
		if e.Type == "response.failed" {
			return modelError("upstream_error")
		}
		if r.ID == "" || r.Status != "completed" || r.Error != nil || r.Incomplete != nil || !s.itemDone || len(r.Output) != s.index+1 {
			return modelError("invalid_terminal_response")
		}
		return s.finish(r.Output)
	case "response.refusal.delta", "response.refusal.done":
		return modelError("refused")
	}
	if s.itemDone || e.Index == nil || *e.Index != s.index {
		return modelError("unexpected_index")
	}
	switch e.Type {
	case "response.output_item.added":
		if s.item.ID != "" || e.Item.ID == "" || e.Item.ID == s.reasoningID {
			return modelError("unexpected_item")
		}
		switch e.Item.Type {
		case "reasoning":
			if s.index != 0 {
				return modelError("unexpected_reasoning")
			}
		case "function_call":
			if e.Item.Name == "" || e.Item.CallID == "" || e.Item.Arguments != "" {
				return modelError("invalid_tool_start")
			}
		case "message":
			if e.Item.Role != "assistant" {
				return modelError("invalid_role")
			}
		default:
			return modelError("unsupported_item")
		}
		s.item = e.Item
		return nil
	case "response.output_item.done":
		if s.item.ID == "" || e.Item.ID != s.item.ID || e.Item.Type != s.item.Type {
			return modelError("item_mismatch")
		}
		if s.item.Type == "reasoning" {
			s.reasoningID = e.Item.ID
			s.item = outputItem{}
			s.index++
			return nil
		}
		if !s.partsDone || !s.matches(e.Item) {
			return modelError("incomplete_item")
		}
		s.itemDone = true
		return nil
	}
	if e.ItemID == "" || e.ItemID != s.item.ID || s.item.Type == "reasoning" {
		return modelError("item_mismatch")
	}
	if s.item.Type == "function_call" {
		if s.partsDone {
			return modelError("unexpected_tool_delta")
		}
		switch e.Type {
		case "response.function_call_arguments.delta":
			limit := 4096
			if s.item.Name == "UpdateTaskPlan" {
				limit = 65536
			}
			if s.delta.Len()+len(e.Delta) > limit {
				return modelError("arguments_too_large")
			}
			s.delta.WriteString(e.Delta)
			s.parts++
		case "response.function_call_arguments.done":
			if s.parts == 0 || e.Arguments != s.delta.String() || !json.Valid([]byte(e.Arguments)) {
				return modelError("invalid_tool_arguments")
			}
			s.partsDone = true
		default:
			return modelError("unexpected_tool_event")
		}
		return nil
	}
	if e.ContentIndex == nil || *e.ContentIndex != 0 {
		return modelError("unexpected_content_index")
	}
	switch e.Type {
	case "response.content_part.added", "response.content_part.done":
		return nil
	case "response.output_text.done":
		if s.partsDone || e.Text != s.delta.String() {
			return modelError("text_mismatch")
		}
		s.partsDone = true
	case "response.output_text.delta":
		if s.partsDone {
			return modelError("unexpected_text_delta")
		}
		if e.Delta == "" {
			return nil
		}
		if end.Fragments == 0 {
			end.First = in.at
		}
		end.Last = in.at
		if s.lastRead != in.reads {
			end.TextReads++
			s.lastRead = in.reads
		}
		end.Fragments++
		s.delta.WriteString(e.Delta)
		if s.emit != nil && s.emit(runtime.ModelDelta{ItemID: e.ItemID, Index: *e.Index, Text: e.Delta, At: in.at}) != nil {
			end.State = "interrupted"
			return modelError("sink_error")
		}
	default:
		return modelError("unexpected_text_event")
	}
	return nil
}

func (s *responseStream) matches(item outputItem) bool {
	if item.ID != s.item.ID || item.Type != s.item.Type || item.Status != "completed" {
		return false
	}
	if item.Type == "function_call" {
		return item.Name == s.item.Name && item.CallID == s.item.CallID && item.Arguments == s.delta.String()
	}
	return item.Role == "assistant" && len(item.Content) == 1 && item.Content[0].Type == "output_text" && item.Content[0].Text == s.delta.String()
}

func (s *responseStream) finish(output []outputItem) error {
	if !s.matches(output[s.index]) || (s.index == 1 && (output[0].Type != "reasoning" || output[0].ID != s.reasoningID)) {
		return modelError("terminal_item_mismatch")
	}
	end := s.end
	if s.item.Type == "function_call" {
		call := runtime.ToolCall{ID: s.item.CallID, Name: s.item.Name, Arguments: s.delta.String(), ArgumentFragments: s.parts}
		if s.index == 1 {
			if output[0].Encrypted == "" {
				return modelError("missing_continuation")
			}
			call.Continuation = output[0].Encrypted
		}
		end.Call, end.FinishReason = call, "tool_calls"
	} else {
		if strings.TrimSpace(s.delta.String()) == "" {
			return modelError("empty_response")
		}
		if s.emit != nil && (end.TextReads < 2 || end.Last.Sub(end.First) < time.Millisecond) {
			return modelError("stream_unverified")
		}
		end.Text, end.FinishReason = s.delta.String(), "stop"
	}
	end.State = "completed"
	return nil
}

// A sealed response is evidence. The agent still checks revocation before
// delivery or dispatch, including pairing an undispatched tool call.
func finishRequest(ctx context.Context, end *runtime.ModelEnd, err *error) {
	if ctx.Err() != nil && end.State != "completed" {
		end.State = "canceled"
		*err = transportError(ctx, ctx.Err())
	}
}
