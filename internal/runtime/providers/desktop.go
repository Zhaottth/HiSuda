package providers

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"github.com/Zhaottth/HiSuda/internal/runtime"
	"image/png"
	"io"
	"net/http"
	"time"
)

// 观察、普通工作和 Skydive 各自绑定对应接口，不跨用途回退。
type DesktopVision struct {
	Work, Sky func(context.Context, runtime.ModelSpec, []byte) ([]byte, error)
	Check     func(context.Context, runtime.ModelSpec) bool
}

func (v DesktopVision) Complete(ctx context.Context, r *runtime.ModelRequest) (runtime.ModelReply, error) {
	result, err := v.Stream(ctx, r, nil)
	return result.ModelReply, err
}
func (v DesktopVision) Stream(ctx context.Context, r *runtime.ModelRequest, _ func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
	var end runtime.ModelEnd
	s, e := r.ClaimDispatch()
	if e == nil && (s.ModelConfigVersion == runtime.ComputerProfile || s.ModelConfigVersion == runtime.SkyProfile) {
		return v.computer(ctx, s)
	}
	denied := errors.New("visual_denied")
	if e != nil || v.Check == nil || s.Observation == nil || s.Observation.Continuous || len(s.Messages) != 1 || len(s.Observation.PNG) > 1<<20 || s.OutputLimit > 512 || s.OutputLimit < 1 || s.Observation.Sequence < 1 || s.Observation.Epoch < 1 || s.Observation.Device == "" {
		return end, denied
	}
	endpoint := "http://127.0.0.1:1234/v1/chat/completions"
	if s.Purpose == "work" && s.Account == "local:demo" && s.ModelRef == "qwen4-35b-a3b" && s.ModelConfigVersion == "demo.v1" {
		if s.Observation.Sequence != 1 {
			return end, denied
		}
	} else if s.Purpose == "skydive" && s.Account == "local:sky" && s.ModelRef == "qwen3.8-27b" && s.ModelConfigVersion == "skydive.local" {
		endpoint = "http://127.0.0.1:1234/v1/responses"
	} else {
		return end, denied
	}
	shape, e := png.DecodeConfig(bytes.NewReader(s.Observation.PNG))
	if e != nil || shape.Width > 1920 || shape.Height > 1080 {
		return end, denied
	}
	image := "data:image/png;base64," + base64.StdEncoding.EncodeToString(s.Observation.PNG)
	prompt := s.Messages[0].Content
	body := map[string]any{"model": s.ModelRef, "stream": false, "temperature": 0}
	if s.Purpose == "work" {
		body["messages"] = []any{map[string]any{"role": "user", "content": []any{map[string]any{"type": "text", "text": prompt}, map[string]any{"type": "image_url", "image_url": map[string]string{"url": image}}}}}
		body["max_tokens"] = s.OutputLimit
		body["chat_template_kwargs"] = map[string]bool{"enable_thinking": false}
	} else {
		body["input"] = []any{map[string]any{"role": "user", "content": []any{map[string]any{"type": "input_text", "text": prompt}, map[string]any{"type": "input_image", "image_url": image}}}}
		body["max_output_tokens"] = s.OutputLimit
		body["store"] = false
		body["reasoning"] = map[string]string{"effort": "none"}
	}
	raw, _ := json.Marshal(body)
	req, e := http.NewRequestWithContext(ctx, "POST", endpoint, bytes.NewReader(raw))
	if e != nil || !v.Check(ctx, s) {
		return end, denied
	}
	req.Header.Set("Content-Type", "application/json")
	end.RequestID = s.RequestID
	end.Model = s.ModelRef
	end.First = time.Now()
	resp, e := (&http.Transport{DisableKeepAlives: true, DisableCompression: true}).RoundTrip(req)
	if e != nil {
		return end, errors.New("vision_unavailable")
	}
	defer resp.Body.Close()
	var out struct {
		ID, Status string
		Choices    []struct {
			Message struct{ Content string }
			Finish  string `json:"finish_reason"`
		}
		Output []struct {
			Type    string
			Content []struct{ Text string }
		}
		Usage struct {
			Prompt     int `json:"prompt_tokens"`
			Completion int `json:"completion_tokens"`
			Input      int `json:"input_tokens"`
			Output     int `json:"output_tokens"`
		}
	}
	if resp.StatusCode != 200 || json.NewDecoder(io.LimitReader(resp.Body, 128<<10)).Decode(&out) != nil || out.ID == "" {
		return end, errors.New("vision_unconfirmed")
	}
	end.ProviderRequestID = out.ID
	end.CompletionID = out.ID
	u := out.Usage
	if s.Purpose == "work" && len(out.Choices) == 1 {
		end.Text = out.Choices[0].Message.Content
		end.FinishReason = out.Choices[0].Finish
		u.Input = u.Prompt
		u.Output = u.Completion
	} else if s.Purpose == "skydive" && out.Status == "completed" {
		for _, o := range out.Output {
			if o.Type == "message" && len(o.Content) == 1 {
				end.Text = o.Content[0].Text
				end.FinishReason = "stop"
			}
		}
	}
	if u.Input < 1 || u.Output < 1 || u.Output > s.OutputLimit {
		return end, errors.New("usage_unconfirmed")
	}
	end.Usage = runtime.Usage{State: "confirmed", Input: u.Input, Output: u.Output}
	if end.Text == "" || end.FinishReason != "stop" || !v.Check(ctx, s) {
		end.Text = ""
		return end, denied
	}
	end.State = "completed"
	return end, nil
}
