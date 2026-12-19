package providers

import (
	"bufio"
	"encoding/base64"
	"encoding/json"
	"io"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

type wireObject = map[string]any

// 各原生协议单独封装系统指令和工具。只发送获准字段，不透传额外参数。
func protocolBody(v ProtocolProfile, s runtime.ModelSpec) ([]byte, error) {
	var fn wireObject
	if len(s.ToolSpecs) > 0 {
		t := s.ToolSpecs[0]
		fn = wireObject{"name": t.Name, "description": t.Description, "parameters": json.RawMessage(t.InputSchema)}
	}
	if v.Provider == "openai-responses" {
		if fn != nil {
			return encodeResponses(s)
		}
		return json.Marshal(wireObject{"model": s.ModelRef, "input": s.Messages, "max_output_tokens": s.OutputLimit, "stream": true, "store": false})
	}
	if v.Provider == "anthropic" || v.Provider == "gemini" {
		var system []string
		var turns []wireObject
		for _, m := range s.Messages {
			if m.Role == "system" {
				if len(turns) > 0 {
					return nil, modelError("unsupported_role_order")
				}
				system = append(system, m.Content)
				continue
			}
			role := m.Role
			if v.Provider == "gemini" {
				if role == "assistant" {
					role = "model"
				}
				turns = append(turns, wireObject{"role": role, "parts": []wireObject{{"text": m.Content}}})
			} else {
				turns = append(turns, wireObject{"role": role, "content": m.Content})
			}
		}
		if len(turns) == 0 {
			return nil, modelError("missing_turn")
		}
		if v.Provider == "anthropic" {
			b := wireObject{"messages": turns, "model": s.ModelRef, "max_tokens": s.OutputLimit, "stream": true}
			if len(system) > 0 {
				b["system"] = strings.Join(system, "\n")
			}
			if fn != nil {
				fn["input_schema"] = fn["parameters"]
				delete(fn, "parameters")
				b["tools"] = []wireObject{fn}
			}
			return json.Marshal(b)
		}
		b := wireObject{"contents": turns, "generationConfig": wireObject{"maxOutputTokens": s.OutputLimit, "candidateCount": 1}}
		if len(system) > 0 {
			b["systemInstruction"] = wireObject{"parts": []wireObject{{"text": strings.Join(system, "\n")}}}
		}
		if fn != nil {
			b["tools"] = []wireObject{{"functionDeclarations": []wireObject{fn}}}
		}
		return json.Marshal(b)
	}
	b := wireObject{"model": s.ModelRef, "messages": s.Messages, "stream": true, "stream_options": wireObject{"include_usage": true}}
	limit := "max_tokens"
	if v.Provider == "openai-chat" {
		limit = "max_completion_tokens"
	}
	b[limit] = s.OutputLimit
	if fn != nil {
		b["tools"] = []wireObject{{"type": "function", "function": fn}}
	}
	if o := s.Observation; o != nil {
		b["messages"] = []wireObject{{"role": "user", "content": []wireObject{
			{"type": "text", "text": s.Messages[0].Content}, {"type": "image_url", "image_url": wireObject{"url": "data:image/png;base64," + base64.StdEncoding.EncodeToString(o.PNG)}}}}}
	}
	return json.Marshal(b)
}

type protocolStream struct {
	*runtime.ModelEnd
	emit             func(runtime.ModelDelta) error
	block            string
	closed, terminal bool
	input, cache     *int
}

func (p *protocolStream) text(s string) error {
	if s == "" {
		return nil
	}
	if p.Call.Name != "" || len(p.Text)+len(s) > 64<<10 {
		return modelError("invalid_content")
	}
	now := time.Now()
	if p.Fragments == 0 {
		p.First = now
	}
	p.Last = now
	p.Fragments++
	p.Text += s
	return p.emit(runtime.ModelDelta{ItemID: p.CompletionID, Text: s, At: now})
}
func (p *protocolStream) tool(id, name, part string) error {
	if p.Text != "" || len(p.Call.Arguments)+len(part) > 4096 || len(id) > 256 || len(name) > 128 {
		return modelError("invalid_tool")
	}
	if p.Call.Name == "" {
		if id == "" || name == "" {
			return modelError("invalid_tool")
		}
		p.Call.ID, p.Call.Name = id, name
	} else if id != "" || name != "" {
		return modelError("multiple_tools")
	}
	if part != "" {
		p.Call.Arguments += part
		p.Call.ArgumentFragments++
	}
	return nil
}

func (p *protocolStream) chat(data string) error {
	if data == "[DONE]" {
		if p.FinishReason == "" {
			return modelError("interrupted")
		}
		p.terminal = true
		return nil
	}
	var x chatChunk
	if json.Unmarshal([]byte(data), &x) != nil || x.Error != nil || x.ID == "" || x.Model != p.Model || p.CompletionID != "" && x.ID != p.CompletionID {
		return modelError("invalid_chunk")
	}
	p.CompletionID = x.ID
	if x.Usage != nil {
		if len(x.Choices) != 0 || p.FinishReason == "" || p.Usage.State == "confirmed" {
			return modelError("invalid_usage")
		}
		p.Usage = x.Usage.usage()
		return nil
	}
	if len(x.Choices) != 1 || p.FinishReason != "" {
		return modelError("invalid_choice")
	}
	c := x.Choices[0]
	if c.Index == nil || *c.Index != 0 || c.Delta.Refusal != "" || c.Delta.Function != nil {
		return modelError("invalid_delta")
	}
	if len(c.Delta.Tools) > 0 {
		var tools []struct {
			Index    *int
			ID, Type string
			Function struct{ Name, Arguments string }
		}
		if json.Unmarshal(c.Delta.Tools, &tools) != nil || len(tools) != 1 || tools[0].Index == nil || *tools[0].Index != 0 ||
			(tools[0].Type != "" && tools[0].Type != "function") {
			return modelError("invalid_tool")
		}
		t := tools[0]
		if err := p.tool(t.ID, t.Function.Name, t.Function.Arguments); err != nil {
			return err
		}
	}
	if c.Finish != "" && c.Finish != "stop" && c.Finish != "tool_calls" {
		return modelError("truncated")
	}
	p.FinishReason = c.Finish
	return p.text(c.Delta.Content)
}

func (p *protocolStream) anthropic(data string) error {
	var x struct {
		Type    string
		Index   *int
		Message struct {
			ID, Model string
			Usage     struct {
				In      *int `json:"input_tokens"`
				Cached  *int `json:"cache_read_input_tokens"`
				Created int  `json:"cache_creation_input_tokens"`
			}
		}
		Block struct{ Type, ID, Name, Text string } `json:"content_block"`
		Delta struct {
			Type, Text string
			Part       string `json:"partial_json"`
			Stop       string `json:"stop_reason"`
		}
		Usage struct {
			Out *int `json:"output_tokens"`
		}
	}
	bad := modelError("invalid_message_event")
	if json.Unmarshal([]byte(data), &x) != nil {
		return bad
	}
	if x.Type == "ping" {
		return nil
	}
	if p.CompletionID == "" {
		u := x.Message.Usage
		if x.Type != "message_start" || x.Message.Model != p.Model || x.Message.ID == "" || u.In == nil || *u.In < 0 || u.Created < 0 {
			return bad
		}
		p.CompletionID = x.Message.ID
		p.input = u.In
		p.cache = u.Cached
		*p.input += u.Created
		if p.cache != nil {
			if *p.cache < 0 {
				return bad
			}
			*p.input += *p.cache
		}
		return nil
	}
	if strings.HasPrefix(x.Type, "content_block_") && (x.Index == nil || *x.Index != 0 || p.closed) {
		return bad
	}
	switch x.Type {
	case "content_block_start":
		if p.block != "" {
			return bad
		}
		p.block = x.Block.Type
		if p.block == "tool_use" {
			return p.tool(x.Block.ID, x.Block.Name, "")
		}
		if p.block == "text" {
			return p.text(x.Block.Text)
		}
	case "content_block_delta":
		if p.block == "tool_use" && x.Delta.Type == "input_json_delta" {
			return p.tool("", "", x.Delta.Part)
		}
		if p.block == "text" && x.Delta.Type == "text_delta" {
			return p.text(x.Delta.Text)
		}
	case "content_block_stop":
		if p.block != "" {
			p.closed = true
			return nil
		}
	case "message_delta":
		if !p.closed || p.FinishReason != "" {
			return bad
		}
		if x.Delta.Stop == "end_turn" && p.block == "text" {
			p.FinishReason = "stop"
		} else if x.Delta.Stop == "tool_use" && p.block == "tool_use" {
			p.FinishReason = "tool_calls"
		} else {
			return bad
		}
		p.Usage = (&tokenCounts{Prompt: p.input, Completion: x.Usage.Out, Details: inputDetails{Cached: p.cache}}).usage()
		return nil
	case "message_stop":
		if p.FinishReason != "" {
			p.terminal = true
			return nil
		}
	}
	return bad
}

func (p *protocolStream) gemini(data string) error {
	var x struct {
		ResponseID, ModelVersion string
		Candidates               []struct {
			Index        int
			FinishReason string
			Content      struct {
				Parts []struct {
					Text         string
					Thought      bool
					FunctionCall *struct {
						ID, Name string
						Args     json.RawMessage
					}
				}
			}
		}
		UsageMetadata struct {
			PromptTokenCount, CandidatesTokenCount, CachedContentTokenCount *int
			ThoughtsTokenCount                                              int
		}
	}
	if json.Unmarshal([]byte(data), &x) != nil || x.ResponseID == "" || x.ModelVersion != p.Model || p.CompletionID != "" && p.CompletionID != x.ResponseID ||
		len(x.Candidates) != 1 || x.Candidates[0].Index != 0 {
		return modelError("invalid_candidate")
	}
	p.CompletionID = x.ResponseID
	c := x.Candidates[0]
	for _, part := range c.Content.Parts {
		if part.Thought {
			continue
		}
		if f := part.FunctionCall; f != nil {
			if part.Text != "" {
				return modelError("mixed_output")
			}
			if f.ID == "" {
				f.ID = x.ResponseID + "/0"
			}
			if err := p.tool(f.ID, f.Name, string(f.Args)); err != nil {
				return err
			}
		} else if err := p.text(part.Text); err != nil {
			return err
		}
	}
	if c.FinishReason != "" {
		if c.FinishReason != "STOP" {
			return modelError("truncated")
		}
		u := x.UsageMetadata
		p.Usage = (&tokenCounts{Prompt: u.PromptTokenCount, Completion: u.CandidatesTokenCount, Details: inputDetails{Cached: u.CachedContentTokenCount}}).usage()
		if u.ThoughtsTokenCount < 0 {
			return modelError("invalid_usage")
		}
		p.Usage.Output += u.ThoughtsTokenCount
		p.FinishReason = "stop"
		if p.Call.Name != "" {
			p.FinishReason = "tool_calls"
		}
		p.terminal = true
	}
	return nil
}

func readProtocol(in io.Reader, provider string, end *runtime.ModelEnd, emit func(runtime.ModelDelta) error) error {
	p := protocolStream{ModelEnd: end, emit: emit}
	consume := p.chat
	switch provider {
	case "gemini":
		consume = p.gemini
	case "anthropic":
		consume = p.anthropic
	}
	scan := bufio.NewScanner(io.LimitReader(in, 1<<20))
	data := ""
	for scan.Scan() {
		line := scan.Text()
		if line == "" {
			if data == "" {
				continue
			}
			if err := consume(data); err != nil {
				return err
			}
			if p.terminal {
				return nil
			}
			data = ""
			continue
		}
		if strings.HasPrefix(line, ":") || strings.HasPrefix(line, "event:") {
			continue
		}
		if !strings.HasPrefix(line, "data:") || !utf8.ValidString(line) || data != "" {
			return modelError("invalid_event")
		}
		data = strings.TrimSpace(line[5:])
	}
	return modelError("interrupted")
}
