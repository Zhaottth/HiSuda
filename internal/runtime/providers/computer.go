package providers

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"image/png"
	"io"
	"net/http"
	"os"
	"slices"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

// 无专用凭据或能力不匹配时在预占前拒绝。发送前仍须再次核权。
func (v DesktopVision) ValidateModel(s runtime.ModelSpec) error {
	switch s.ModelConfigVersion {
	case runtime.SkyProfile:
		if v.Sky != nil && s.Purpose == "skydive" && s.Account == runtime.DevAccount("tencent:sky") && s.Observation != nil && !s.Observation.Continuous {
			return nil
		}
	case runtime.ComputerProfile:
		if v.Work != nil && s.Purpose == "work" && s.Observation != nil && !s.Observation.Continuous {
			return nil
		}
	case "demo.v1", "skydive.local":
		if v.Check != nil {
			return nil
		}
	}
	return errors.New("desktop_profile_unavailable")
}

func (v DesktopVision) SkydiveReady() bool { return v.Sky != nil }

// 普通工作与加速分开注入，禁止跨用途借用。
func HunyuanComputer() *DesktopVision {
	key := os.Getenv("HISUDA_HUNYUAN_WORK_KEY")
	v := &DesktopVision{}
	if key != "" && os.Getenv("HISUDA_COMPUTER_MODEL") == "hy4-flash" {
		v.Work = hunyuanCall(key, runtime.DevAccount(key))
	}
	if sk := os.Getenv("HISUDA_HUNYUAN_SKYDIVE_KEY"); sk != "" && sk != key && os.Getenv("HISUDA_SKYDIVE") == "tencent:sky" {
		v.Sky = hunyuanCall(sk, runtime.DevAccount("tencent:sky"))
	}
	if v.Work == nil && v.Sky == nil {
		return nil
	}
	return v
}
func hunyuanCall(key, ref string) func(context.Context, runtime.ModelSpec, []byte) ([]byte, error) {
	return func(ctx context.Context, s runtime.ModelSpec, b []byte) ([]byte, error) {
		if s.Account != ref {
			return nil, errors.New("invalid_account")
		}
		req, e := http.NewRequestWithContext(ctx, "POST", "https://tokenhub.tencentmaas.com/v1/chat/completions", bytes.NewReader(b))
		if e != nil {
			return nil, e
		}
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Authorization", "Bearer "+key)
		res, e := (&http.Transport{DisableKeepAlives: true, TLSHandshakeTimeout: 6 * time.Second}).RoundTrip(req)
		if e != nil || res.StatusCode != 200 {
			if res != nil {
				res.Body.Close()
			}
			return nil, errors.New("computer_vision_unconfirmed")
		}
		defer res.Body.Close()
		return io.ReadAll(io.LimitReader(res.Body, 128<<10))
	}
}

func (v DesktopVision) computer(ctx context.Context, s runtime.ModelSpec) (runtime.ModelEnd, error) {
	var end runtime.ModelEnd
	bad := errors.New("computer_vision_denied")
	o := s.Observation
	call := v.Work
	if o == nil {
		return end, bad
	}
	toolsForFrame := runtime.ComputerTools(o.FrameID)
	if s.Purpose == "skydive" && s.ModelConfigVersion == runtime.SkyProfile && s.Account == runtime.DevAccount("tencent:sky") && len(o.Targets) <= 128 {
		call = v.Sky
		toolsForFrame = runtime.SkyTools(o.FrameID, o.Targets)
	} else if s.Purpose != "work" || s.ModelConfigVersion != runtime.ComputerProfile {
		return end, bad
	}
	if call == nil || s.ModelRef != "hy4-flash" || s.OutputLimit != 512 || len(s.Messages) != 2 || len(s.InputIDs) != 1 || o == nil || o.Device == "" || o.Epoch < 1 || o.Continuous || o.Sequence < 1 || o.Sequence > runtime.ComputerLimit || len(o.FrameID) != 8 || len(o.PNG) > 1<<20 || !slices.Equal(s.ToolSpecs, toolsForFrame) {
		return end, bad
	}
	conf, e := png.DecodeConfig(bytes.NewReader(o.PNG))
	if e != nil || conf.Width != 1920 || conf.Height != 1080 {
		return end, bad
	}
	var tools []any
	for _, t := range s.ToolSpecs {
		tools = append(tools, map[string]any{"type": "function", "function": map[string]any{"name": t.Name, "parameters": json.RawMessage(t.InputSchema)}})
	}
	image := "data:image/png;base64," + base64.StdEncoding.EncodeToString(o.PNG)
	payload, e := json.Marshal(map[string]any{"model": s.ModelRef, "temperature": 0, "stream": false, "max_tokens": s.OutputLimit, "tools": tools, "messages": []any{
		s.Messages[0], map[string]any{"role": "user", "content": []any{map[string]string{"type": "text", "text": s.Messages[1].Content}, map[string]any{"type": "image_url", "image_url": map[string]string{"url": image}}}},
	}})
	if e != nil {
		return end, bad
	}
	ctx, cancel := context.WithDeadline(ctx, s.Deadline)
	defer cancel()
	if ctx.Err() != nil || !runtime.ComputerCurrent(ctx) {
		return end, bad
	}
	end.RequestID = s.RequestID
	end.Model = s.ModelRef
	end.First = time.Now()
	raw, e := call(ctx, s, payload)
	if e != nil {
		return end, e
	}
	var answer struct {
		ID      string
		Choices []struct {
			Finish  string `json:"finish_reason"`
			Message struct {
				Content string
				Calls   []struct {
					ID, Type string
					Function struct{ Name, Arguments string }
				} `json:"tool_calls"`
			}
		}
		Usage struct {
			Input  int `json:"prompt_tokens"`
			Output int `json:"completion_tokens"`
		}
	}
	if json.Unmarshal(raw, &answer) != nil || answer.ID == "" || len(answer.Choices) != 1 || answer.Usage.Input < 1 || answer.Usage.Output < 1 || answer.Usage.Output > s.OutputLimit {
		return end, bad
	}
	end.Usage = runtime.Usage{State: "confirmed", Input: answer.Usage.Input, Output: answer.Usage.Output}
	end.ProviderRequestID = answer.ID
	end.CompletionID = answer.ID
	ch := answer.Choices[0]
	end.FinishReason = ch.Finish
	calls := ch.Message.Calls
	if ch.Finish == "tool_calls" && len(calls) == 1 && calls[0].Type == "function" && calls[0].ID != "" {
		rawCall := runtime.ToolCall{ID: calls[0].ID, Name: calls[0].Function.Name, Arguments: calls[0].Function.Arguments}
		prof := runtime.ResolveComputerModelProfile(s.ModelRef, s.ModelConfigVersion)
		normCall, normErr := runtime.NormalizeComputerToolCall(rawCall, prof.Coords)
		if normErr != nil {
			return end, bad
		}
		end.Call = normCall
	} else if ch.Finish == "stop" && len(calls) == 0 && ch.Message.Content != "" {
		end.Text = ch.Message.Content
	} else {
		return end, bad
	}
	end.State = "completed"
	return end, nil
}
