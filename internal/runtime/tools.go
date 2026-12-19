package runtime

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

const (
	maxArgumentBytes         = 256
	maxFactor          int64 = 1_000_000
	maxProduct               = maxFactor * maxFactor
	defaultCancelGrace       = 25 * time.Millisecond
)

// Value-only spec: each model request pins its own immutable copy. The local
// pure tool has no targets, read/write resources, conflict keys or async job.
type ToolSpec struct {
	Name, Version, Description                         string
	InputSchema, OutputSchema, SchemaDigest            string
	Scope, Target, SideEffectClass, Executor, Metering string
	Timeout                                            time.Duration
	Idempotent, Async, Query, Cancel, Yield            bool
}

type ToolCall struct {
	ID, Name, Arguments string
	ArgumentFragments   int `json:"-"`
	// Provider-only opaque state for the immediate follow-up. Never history.
	Continuation string `json:"-"`
}

type ToolCallContext struct {
	SessionID, RunID, RequestID, CallID string
	Version, ArgsDigest                 string
}

type product struct {
	Product int64 `json:"product"`
}

type ToolOutcome struct {
	Status   string   `json:"status"`
	Data     *product `json:"data,omitempty"`
	Code     string   `json:"code,omitempty"`
	Executed bool     `json:"executed"`
}

type factors struct {
	A int64 `json:"a"`
	B int64 `json:"b"`
}

// Only the local registry issues this permit, after exact schema validation.
type toolPermit struct {
	ToolCallContext
	spec  ToolSpec
	args  factors
	scope *CancellationScope
}

type ToolHandler func(context.Context, toolPermit) ToolOutcome

type registeredTool struct {
	spec   ToolSpec
	handle ToolHandler
}

func asyncMultiplyTool() registeredTool {
	tool := registerMultiply()
	tool.spec.Async, tool.spec.Yield = true, true
	return tool
}

func registerMultiply() registeredTool {
	integer := fmt.Sprintf(`{"type":"integer","minimum":%d,"maximum":%d}`, -maxFactor, maxFactor)
	input := fmt.Sprintf(`{"type":"object","properties":{"a":%s,"b":%s},"required":["a","b"],"additionalProperties":false}`, integer, integer)
	output := fmt.Sprintf(`{"type":"object","properties":{"product":{"type":"integer","minimum":%d,"maximum":%d}},"required":["product"],"additionalProperties":false}`, -maxProduct, maxProduct)
	return registeredTool{
		spec: ToolSpec{
			Name: "multiply_integers", Version: "1", Description: "Compute the exact product of integers a and b.",
			InputSchema: input, OutputSchema: output, SchemaDigest: digest(input + "\n" + output),
			Scope: "dev.compute", Target: "none", SideEffectClass: "pure", Executor: "runtime", Metering: "free",
			Timeout: 100 * time.Millisecond, Idempotent: true,
		},
		handle: multiply,
	}
}

func digest(text string) string {
	return fmt.Sprintf("%x", sha256.Sum256([]byte(text)))
}

// Decode this one closed schema token by token. Struct unmarshalling would
// accept case variants, duplicate keys, and null in place of an integer.
func decodeFactors(raw string) (factors, bool) {
	if len(raw) > maxArgumentBytes || !utf8.ValidString(raw) {
		return factors{}, false
	}
	d := json.NewDecoder(strings.NewReader(raw))
	d.UseNumber()
	if tok, err := d.Token(); err != nil || tok != json.Delim('{') {
		return factors{}, false
	}
	var args factors
	var a, b bool
	for d.More() {
		key, err := d.Token()
		if err != nil {
			return factors{}, false
		}
		token, err := d.Token()
		number, ok := token.(json.Number)
		if err != nil || !ok {
			return factors{}, false
		}
		value, err := strconv.ParseInt(string(number), 10, 64)
		if err != nil || value < -maxFactor || value > maxFactor {
			return factors{}, false
		}
		switch {
		case key == "a" && !a:
			args.A, a = value, true
		case key == "b" && !b:
			args.B, b = value, true
		default:
			return factors{}, false
		}
	}
	if tok, err := d.Token(); err != nil || tok != json.Delim('}') || !a || !b {
		return factors{}, false
	}
	_, err := d.Token()
	return args, err == io.EOF
}

func (a *AgentState) cancelGrace() time.Duration {
	if a.toolCancelGrace > 0 {
		return a.toolCancelGrace
	}
	return defaultCancelGrace
}

func (a *AgentState) executeTool(parent context.Context, run, request string, pinned ToolSpec, call ToolCall, late ...func(<-chan ToolOutcome)) ToolOutcome {
	tool := a.tool
	if tool.handle == nil || call.Name != tool.spec.Name || pinned != tool.spec ||
		run == "" || request == "" || call.ID == "" || a.sessionID == "" {
		return ToolOutcome{Status: "Denied", Code: "tool_not_permitted"}
	}
	// Never dispatch after cancellation, revocation, or deadline expiry.
	if reason := reasonFromContext(parent); reason != TerminationNone {
		return stoppedTool(reason)
	}
	args, ok := decodeFactors(call.Arguments)
	if !ok {
		return ToolOutcome{Status: "KnownFailure", Code: "invalid_arguments"}
	}
	toolScope := NewCancellationScope(parent, time.Now().Add(pinned.Timeout))
	defer toolScope.Close()
	if reason := toolScope.Reason(); reason != TerminationNone {
		return stoppedTool(reason)
	}
	canonical, _ := json.Marshal(args)
	permit := toolPermit{
		ToolCallContext: ToolCallContext{SessionID: a.sessionID, RunID: run, RequestID: request, CallID: call.ID, Version: pinned.Version, ArgsDigest: digest(string(canonical))},
		spec:            pinned, args: args, scope: toolScope,
	}
	done := make(chan ToolOutcome, 1)
	go func() {
		done <- tool.handle(toolScope.Context(), permit)
	}()
	var result ToolOutcome
	select {
	case result = <-done:
	case <-toolScope.Context().Done():
		// Allow cooperative handlers to report their real outcome; if stop
		// cannot be confirmed promptly, surface Unknown instead of fake stop.
		timer := time.NewTimer(a.cancelGrace())
		select {
		case result = <-done:
			timer.Stop()
		case <-timer.C:
			if len(late) > 0 {
				late[0](done)
			}
			return ToolOutcome{Status: "Unknown", Code: toolCancelCode(toolScope.Reason()), Executed: true}
		}
	}
	switch result.Status {
	case "Completed":
		if !result.Executed || result.Data == nil || result.Code != "" ||
			result.Data.Product < -maxProduct || result.Data.Product > maxProduct {
			return ToolOutcome{Status: "KnownFailure", Code: "invalid_result", Executed: result.Executed}
		}
		return result
	case "Unknown":
		if result.Code == "" {
			if reason := toolScope.Reason(); reason != TerminationNone {
				result.Code = toolCancelCode(reason)
			} else {
				result.Code = "external_stop_unverified"
			}
		}
		result.Data = nil
		return result
	case "Denied", "KnownFailure", "Pending", "NeedsInput":
		return result
	default:
		if reason := toolScope.Reason(); reason != TerminationNone {
			return ToolOutcome{Status: "Unknown", Code: toolCancelCode(reason), Executed: result.Executed}
		}
		return ToolOutcome{Status: "KnownFailure", Code: "invalid_result", Executed: result.Executed}
	}
}

func toolCancelCode(reason TerminationReason) string {
	switch reason {
	case TerminationTimeout:
		return "tool_timeout"
	case TerminationRevoked:
		return "revoked"
	default:
		return "canceled"
	}
}

func stoppedTool(reason TerminationReason) ToolOutcome {
	return ToolOutcome{Status: "KnownFailure", Code: toolCancelCode(reason)}
}

func multiply(ctx context.Context, p toolPermit) ToolOutcome {
	if reason := reasonFromContext(ctx); reason != TerminationNone {
		return stoppedTool(reason)
	}
	return ToolOutcome{Status: "Completed", Data: &product{Product: p.args.A * p.args.B}, Executed: true}
}

func registerSendMessage(audience string) registeredTool {
	const schema = `{"type":"object","properties":{"body":{"type":"string"}},"required":["body"],"additionalProperties":false}`
	return registeredTool{spec: ToolSpec{Name: "SendMessage", Version: "1", Executor: "product",
		Description: "Send your complete reply to the user in this private chat. Only this tool is visible. Put the answer in body. Never include internal details.",
		Scope:       "dm.reply", Target: audience, SideEffectClass: "publish", InputSchema: schema, SchemaDigest: digest(schema), Idempotent: true}}
}

func (a *AgentState) sendMessage(ctx context.Context, end ModelEnd) error {
	call := end.Call
	// 原始调用已密封，仍由发布事务复核。仅对本地参数校验剥离建群字段。
	if raw, ok := a.dm.groupArguments(call.Arguments); ok {
		call.Arguments = raw
	} else {
		return a.finishSend(ctx, end, nil)
	}
	if a.dm.canReact() && call.Name == a.tool.spec.Name && a.tool.spec.Target == a.dm.Audience {
		raw, only, ok := a.dm.reactionArguments(call.Arguments)
		if !ok {
			return a.finishSend(ctx, end, nil)
		}
		if only {
			empty := ""
			return a.finishSend(ctx, end, &empty)
		}
		call.Arguments = raw
	}
	if a.dm.Decision && call.Name == "TaskAction" && a.tool.spec.Name == call.Name && a.tool.spec.Target == a.dm.Audience {
		scope := taskActionScope{Computer: a.dm.Computer, TaskIDs: a.dm.Candidates, BotIDs: a.dm.Delegates, InputRefs: a.dm.Sources, AllowSilent: a.dm.Silent, AllowRecipientDM: a.dm.RecipientDM}
		proposal, err := scope.decode(call.Arguments)
		if err != nil || len(proposal.Actions) == 0 && proposal.Reply == "" {
			return a.finishSend(ctx, end, nil)
		}
		return a.finishSend(ctx, end, &proposal.Reply)
	}
	if a.dm.Decision || call.Name != "SendMessage" || a.tool.spec.Target != a.dm.Audience {
		return &ModelError{"invalid_send_target"}
	}
	d := json.NewDecoder(strings.NewReader(call.Arguments))
	open, err := d.Token()
	if err != nil || open != json.Delim('{') {
		return a.finishSend(ctx, end, nil)
	}
	attach := a.dm.FileShare != "" && a.dm.Target == "" && !a.dm.Resume
	multi := len(a.dm.Sources) > 1
	if a.dm.Target != "" || attach || multi {
		var body string
		seen := map[string]bool{}
		for d.More() {
			tok, e := d.Token()
			k, ok := tok.(string)
			if e != nil || !ok || seen[k] {
				return a.finishSend(ctx, end, nil)
			}
			seen[k] = true
			switch k {
			case "body":
				if d.Decode(&body) != nil {
					return a.finishSend(ctx, end, nil)
				}
			case "attachment":
				var ref *string
				if !attach || d.Decode(&ref) != nil || ref != nil && *ref != a.dm.FileShare {
					return a.finishSend(ctx, end, nil)
				}
			case "answered":
				var ids []string
				if !multi || d.Decode(&ids) != nil || len(ids) == 0 {
					return a.finishSend(ctx, end, nil)
				}
				for i, id := range ids {
					if !slices.Contains(a.dm.Sources, id) || slices.Contains(ids[:i], id) {
						return a.finishSend(ctx, end, nil)
					}
				}
			case "amend_source":
				var id *string
				if !multi || a.dm.Target == "" || d.Decode(&id) != nil || id != nil && !slices.Contains(a.dm.Sources, *id) {
					return a.finishSend(ctx, end, nil)
				}
			case "amend":
				if a.dm.Target == "" {
					return a.finishSend(ctx, end, nil)
				}
				var change *bool
				if d.Decode(&change) != nil || change == nil {
					return a.finishSend(ctx, end, nil)
				}
			default:
				return a.finishSend(ctx, end, nil)
			}
		}
		if multi && (!seen["answered"] || a.dm.Target != "" && (!seen["amend"] || !seen["amend_source"])) || attach && !seen["attachment"] || strings.TrimSpace(body) == "" || strings.ContainsRune(body, 0) {
			return a.finishSend(ctx, end, nil)
		}
		return a.finishSend(ctx, end, &body)
	}
	key, err := d.Token()
	var body string
	if err != nil || key != "body" || d.Decode(&body) != nil || d.More() || strings.TrimSpace(body) == "" || strings.ContainsRune(body, 0) {
		return a.finishSend(ctx, end, nil)
	}
	// validCall already checked the complete document and byte limit.
	return a.finishSend(ctx, end, &body)
}

func (a *AgentState) finishSend(ctx context.Context, end ModelEnd, body *string) error {
	call := end.Call
	s := a.store
	var receipt struct {
		ID       string `json:"message_id"`
		Silent   bool
		Answered []string
	}
	if err := s.pool.QueryRow(ctx, "select run.send_message($1,$2,$3,$4,$5,$6,$7)", s.run, s.worker, s.generation, end.RequestID, call.ID, body, s.revision).Scan(&receipt); err != nil {
		check, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		if e := s.pool.QueryRow(check, "select run.send_receipt($1,$2,$3,$4,$5)", s.run, s.worker, s.generation, end.RequestID, call.ID).Scan(&receipt); e != nil {
			return errors.Join(dbFailure("send_message", err), dbFailure("send_receipt", e))
		}
	}
	if receipt.ID == "" && !receipt.Silent {
		return &ModelError{"send_denied"}
	}
	a.steering.markProcessed(receipt.Answered)
	return nil
}
