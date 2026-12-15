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

const endpoint = "https://api.openai.com/v1/chat/completions"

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
	Prompt     *int `json:"prompt_tokens"`
	Completion *int `json:"completion_tokens"`
}

func (u *tokenCounts) usage() runtime.Usage {
	if u == nil || u.Prompt == nil || u.Completion == nil || *u.Prompt < 0 || *u.Completion < 0 {
		return runtime.Usage{State: "unknown"}
	}
	return runtime.Usage{State: "confirmed", Input: *u.Prompt, Output: *u.Completion}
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

func send(ctx context.Context, s runtime.ModelSpec, b chatBody, r *runtime.ModelReply) (io.ReadCloser, error) {
	key := strings.TrimSpace(os.Getenv(runtime.DevKey))
	if key == "" {
		return nil, modelError("missing_test_key")
	}
	payload, err := json.Marshal(b)
	if err != nil {
		return nil, modelError("invalid_request")
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(payload))
	if err != nil {
		return nil, modelError("invalid_request")
	}
	req.Header.Set("Authorization", "Bearer "+key)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Client-Request-Id", s.RequestID)
	// One fresh HTTP/1 connection. No redirect, connection reuse or replay.
	req.GetBody = nil
	var protocols http.Protocols
	protocols.SetHTTP1(true)
	transport := &http.Transport{
		Protocols: &protocols, DisableKeepAlives: true, Proxy: http.ProxyFromEnvironment,
		DialContext:         (&net.Dialer{Timeout: 8 * time.Second}).DialContext,
		TLSHandshakeTimeout: 8 * time.Second, MaxResponseHeaderBytes: 64 << 10,
	}
	resp, err := transport.RoundTrip(req)
	if err != nil {
		return nil, transportError(ctx, err)
	}
	r.ProviderRequestID = resp.Header.Get("X-Request-Id")
	if resp.StatusCode == http.StatusOK {
		if b.Stream && !strings.EqualFold(strings.TrimSpace(strings.SplitN(resp.Header.Get("Content-Type"), ";", 2)[0]), "text/event-stream") {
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
	defer func() {
		if ctx.Err() != nil {
			end.State = "canceled"
			err = transportError(ctx, ctx.Err())
		}
	}()
	if ctx.Err() != nil {
		return end, transportError(ctx, ctx.Err())
	}
	payload := chatBody{Model: s.ModelRef, Messages: s.Messages, Reasoning: "low", Limit: s.OutputLimit}
	if emit != nil {
		payload.Stream = true
		payload.Options = &streamOptions{IncludeUsage: true}
	}
	body, err := send(ctx, s, payload, r)
	if err != nil {
		return end, err
	}
	defer body.Close()
	if emit != nil {
		err = decodeStream(ctx, body, &end, emit)
	} else {
		err = decodeReply(ctx, body, r)
	}
	return end, err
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
			Message struct{ Content, Refusal string }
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
