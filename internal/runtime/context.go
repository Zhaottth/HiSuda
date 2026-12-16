package runtime

import (
	"context"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"time"
)

// Build a fresh projection. Never edit the user's original message or put
// the dynamic context in the system prompt, history, or a synthetic turn.
func (a *AgentState) project(req *ModelRequest, data TurnContext) error {
	if a.dm != nil {
		return a.dm.project(&req.spec, a.History(), a.tool.spec)
	}
	if data.Now.IsZero() {
		data.Now = time.Now()
	}
	if data.Zone == "" {
		data.Zone = data.Now.Location().String()
	}
	tail, err := json.Marshal(data)
	if err != nil {
		return &ModelError{"invalid_context"}
	}
	messages := []Message{{Role: "system", Content: platformRules}, {Role: "system", Content: persona}}
	var inputs []string
	a.mu.Lock()
	for _, entry := range a.history {
		if entry.Interrupted {
			continue
		}
		if entry.Message.Call.ID != "" && !a.toolsEnabled {
			a.mu.Unlock()
			return errors.New("tool_context_unavailable")
		}
		messages = append(messages, entry.Message)
		if entry.InputID != "" {
			inputs = append(inputs, entry.InputID)
		}
	}
	a.mu.Unlock()
	messages[len(messages)-1].Content += tailMarker + string(tail)
	encoded, err := json.Marshal(messages)
	size := len(encoded)
	if a.toolsEnabled {
		req.spec.ToolSpecs = []ToolSpec{a.tool.spec}
		req.spec.ModelConfigVersion += "+responses-multiply-v1"
		size += len(a.tool.spec.InputSchema) + len(a.tool.spec.Description) + len(a.tool.spec.Name)
	}
	if err != nil || size > maxContextBytes {
		return &ModelError{"context_capacity_exceeded"}
	}
	req.spec.Messages, req.spec.InputIDs = messages, inputs
	return nil
}

// History sequence orders committed facts. Input order and the order in which
// those inputs entered model context may be different (delayed follow-ups).
type recovery struct {
	modes    map[string]string
	requests map[string]bool
	selected []string
	request  string
	start    int64
	call     *fact
	callSeq  int64
}

func (r *recovery) consume(a *AgentState, f fact, n, parent int64) error {
	q := a.steering
	switch f.Kind {
	case "user_input":
		if f.Input == "" || parent != 0 || f.Message == nil || f.Message.Role != "user" || f.Message.Call != (ToolCall{}) || f.Message.ToolCallID != "" ||
			(f.Mode != "direct" && f.Mode != "steer" && f.Mode != "follow") {
			return errors.New("invalid_input_source")
		}
		_, dup, err := q.enqueue(f.Input, f.Message.Content, f.Mode)
		if err != nil || dup {
			return errors.New("invalid_input_record")
		}
		q.drain()
		r.modes[f.Input] = f.Mode
	case "control":
		if r.request != "" || f.State != "request_started" || parent != 0 || f.Request == "" || r.requests[f.Request] || len(f.Inputs) == 0 ||
			len(f.Inputs) < len(r.selected) || !slices.Equal(f.Inputs[:len(r.selected)], r.selected) {
			return errors.New("invalid_request_lineage")
		}
		for _, id := range f.Inputs[len(r.selected):] {
			item, ok := q.seen[id]
			if !ok || !a.appendInput(item) {
				return errors.New("missing_or_duplicate_source")
			}
		}
		r.selected = f.Inputs
		r.start = n
		r.request = f.Request
		r.requests[f.Request] = true
		q.markProjected(f.Inputs)
	case "model_response":
		if r.request == "" || r.request != f.Request || r.start != parent || r.call != nil || f.Message == nil || f.Message.Role != "assistant" || f.Message.Call != (ToolCall{}) || f.Message.ToolCallID != "" {
			return errors.New("orphan_response")
		}
		switch f.State {
		case "completed":
			if strings.TrimSpace(f.Message.Content) == "" {
				return errors.New("empty_response")
			}
			q.markProcessed(r.selected)
		case "interrupted":
		default:
			return errors.New("invalid_response_state")
		}
		if f.Message.Content != "" {
			a.appendEntry(Entry{RequestID: f.Request, Message: *f.Message, Interrupted: f.State == "interrupted"})
		}
		r.request = ""
		a.postTool = false
	case "tool_call":
		if f.Request != r.request || parent != r.start || r.call != nil || f.Message == nil || f.Message.Role != "assistant" || f.Message.Content != "" || !validCall(f.Message.Call) || f.Call != f.Message.Call.ID {
			return errors.New("orphan_call")
		}
		r.call = &f
		r.callSeq = n
	case "tool_result":
		if r.call == nil || r.request != f.Request || r.callSeq != parent || f.Call != r.call.Call || f.Message == nil || f.Message.Role != "tool" || f.Message.ToolCallID != f.Call || f.Message.Call != (ToolCall{}) {
			return errors.New("orphan_tool_result")
		}
		var result ToolOutcome
		if json.Unmarshal([]byte(f.Message.Content), &result) != nil {
			return errors.New("invalid_tool_result")
		}
		switch result.Status {
		case "Completed":
			_, valid := decodeFactors(r.call.Message.Call.Arguments)
			if !valid || r.call.Message.Call.Name != a.tool.spec.Name || !result.Executed || result.Data == nil || result.Code != "" {
				return errors.New("missing_tool_evidence")
			}
		case "Denied", "KnownFailure":
			if result.Code == "" || result.Data != nil {
				return errors.New("missing_tool_reason")
			}
		case "Unknown":
			return errors.New("tool_outcome_unknown")
		default:
			return errors.New("invalid_tool_status")
		}
		// The complete protocol package is installed together, never half a call.
		a.appendEntry(Entry{RequestID: f.Request, Message: *r.call.Message}, Entry{RequestID: f.Request, Message: *f.Message})
		r.call = nil
		r.request = ""
		a.postTool = true
	default:
		return errors.New("unknown_history_kind")
	}
	return nil
}

func (r *recovery) finish(a *AgentState, data []byte) error {
	if r.call != nil {
		return errors.New("tool_result_missing")
	}
	if r.request != "" {
		return errors.New("request_outcome_unknown")
	}
	var w struct {
		Version              int `json:"schema_version"`
		Received             int
		Projected, Processed []string
	}
	actual := a.Watermarks()
	slices.Sort(actual.ProjectedIDs)
	slices.Sort(actual.ProcessedIDs)
	if json.Unmarshal(data, &w) != nil || w.Version != 1 || w.Received != actual.ReceivedSeq ||
		!slices.Equal(w.Projected, actual.ProjectedIDs) || !slices.Equal(w.Processed, actual.ProcessedIDs) {
		return errors.New("history_watermark_invalid")
	}
	for _, id := range actual.PendingIDs {
		item := a.steering.seen[id]
		if a.historyInputs[id] {
			continue
		}
		if r.modes[id] == "follow" {
			a.followUps.pending = append(a.followUps.pending, item)
		} else {
			a.steering.pending = append(a.steering.pending, item)
		}
	}
	a.needsResume = len(actual.PendingIDs) > 0
	return nil
}

// Re-enter the same loop without inserting a synthetic input or replaying a tool.
func (a *AgentState) resume(ctx context.Context, emit func(ModelDelta) error) ([]ModelEnd, error) {
	if a.store != nil && a.store.unsent != nil && !a.toolsEnabled {
		return nil, errors.New("tool_context_unavailable")
	}
	if err := a.recoverInput(ctx); err != nil {
		return nil, err
	}
	if !a.needsResume {
		return nil, errors.New("nothing_pending")
	}
	if reason := reasonFromContext(ctx); reason != TerminationNone {
		return nil, terminationErr(reason, nil)
	}
	if s := a.store; s != nil && s.unsent != nil {
		f := s.unsent
		if err := s.pool.QueryRow(ctx, "select run.skip_unsent($1,$2,$3,$4,$5,$6)", s.run, s.worker, s.generation, s.revision, f.Request, f.Call).Scan(&s.revision); err != nil {
			s.end("interrupted")
			return nil, dbFailure("skip_unsent", err)
		}
		reply := Message{Role: "tool", ToolCallID: f.Call, Content: `{"status":"KnownFailure","code":"skipped","executed":false}`}
		a.appendEntry(Entry{RequestID: f.Request, Message: *f.Message}, Entry{RequestID: f.Request, Message: reply})
		a.postTool = true
		s.unsent = nil
	}
	if a.postTool && !a.toolsEnabled {
		return nil, errors.New("tool_context_unavailable")
	}
	pending := a.Watermarks().PendingIDs
	if len(pending) == a.followUps.Pending() {
		item, ok := a.followUps.pop()
		if !ok {
			return nil, errors.New("followup_missing")
		}
		a.appendInput(item)
	}
	a.needsResume = false
	id := newID()
	return a.run(ctx, newRequest(id, id, nil, nil), TurnContext{}, emit, a.postTool)
}

// A change is a proposal tied to the authenticated source. The model cannot
// choose another room, provide a replacement source or set a revision.
func (m *dmManifest) sendTool() registeredTool {
	tool := registerSendMessage(m.Audience)
	if m.Target != "" {
		tool.spec.Description = "Reply privately. Set amend only if the user actually changes the referenced work. A question, progress inquiry or conversation is not a change. Keep a mixed request intact."
		tool.spec.InputSchema = `{"type":"object","properties":{"body":{"type":"string"},"amend":{"type":"boolean"}},"required":["body","amend"],"additionalProperties":false}`
		tool.spec.SchemaDigest = digest(tool.spec.InputSchema)
	}
	return tool
}
