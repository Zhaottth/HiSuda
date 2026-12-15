package providers

import (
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
	r := runtime.ModelReply{Usage: runtime.Usage{State: "unknown"}}
	s, err := req.Claim()
	if err != nil {
		return r, err
	}
	r.RequestID, r.Model = s.RequestID, s.ModelRef
	ctx, cancel := context.WithDeadline(parent, s.Deadline)
	defer cancel()
	if ctx.Err() != nil {
		return r, transportError(ctx, ctx.Err())
	}
	body, err := send(ctx, s, chatBody{Model: s.ModelRef, Messages: s.Messages, Reasoning: "low", Limit: s.OutputLimit}, &r)
	if err != nil {
		return r, err
	}
	defer body.Close()
	data, err := io.ReadAll(io.LimitReader(body, 1<<20+1))
	if err != nil {
		return r, transportError(ctx, err)
	}
	if len(bytes.TrimSpace(data)) == 0 {
		return r, modelError("empty_response")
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
		return r, modelError("invalid_response")
	}
	r.Usage = reply.Usage.usage()
	r.CompletionID = reply.ID
	if len(reply.Choices) == 0 {
		return r, modelError("empty_response")
	}
	if len(reply.Choices) != 1 || reply.ID == "" || reply.Model == "" {
		return r, modelError("invalid_response")
	}
	r.Model = reply.Model
	c := reply.Choices[0]
	r.FinishReason = c.Finish
	if c.Message.Refusal != "" || c.Finish == "content_filter" {
		return r, modelError("refused")
	}
	if c.Finish != "stop" && c.Finish != "length" {
		return r, modelError("unexpected_finish")
	}
	if strings.TrimSpace(c.Message.Content) == "" {
		return r, modelError("empty_response")
	}
	r.Text = c.Message.Content
	return r, nil
}
