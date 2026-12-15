package providers

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

// Fault injection exercises only the protocol. TestT0402 runs the provider.
func TestResponsesToolStream(t *testing.T) {
	const start = "data: " + `{"type":"response.created","response":{"id":"r","model":"m"}}` + "\n\n"
	const add = "data: " + `{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc","call_id":"cid","name":"multiply_integers","arguments":""}}` + "\n\n"
	const prefix = `"response_id":"r","output_index":0,"item_id":"fc"`
	const part1 = "data: " + `{"type":"response.function_call_arguments.delta",` + prefix + `,"delta":"{\"a\":3,"}` + "\n\n"
	const part2 = "data: " + `{"type":"response.function_call_arguments.delta",` + prefix + `,"delta":"\"b\":7}"}` + "\n\n"
	const args = `"{\"a\":3,\"b\":7}"`
	const done = "data: " + `{"type":"response.function_call_arguments.done",` + prefix + `,"arguments":` + args + `}` + "\n\n"
	const item = `{"type":"function_call","status":"completed","id":"fc","call_id":"cid","name":"multiply_integers","arguments":` + args + `}`
	const itemDone = "data: " + `{"type":"response.output_item.done","output_index":0,"item":` + item + `}` + "\n\n"
	const finish = "event: response.completed\ndata: " + `{"type":"response.completed","response":{"id":"r","model":"m","status":"completed","output":[` + item + `],"usage":{"input_tokens":101,"input_tokens_details":{"cached_tokens":20},"output_tokens":9}}}` + "\n\n"
	const partial = start + add + part1
	const beforeDone = partial + part2
	const beforeItem = beforeDone + done
	const beforeEnd = beforeItem + itemDone
	const wire = beforeEnd + finish
	for _, tc := range []struct{ name, wire, code string }{
		{"ok", wire, ""},
		{"partial", partial, "interrupted"},
		{"missingTerminal", beforeEnd, "interrupted"},
		{"unterminated", strings.TrimSuffix(wire, "\n"), "interrupted"},
		{"incomplete", partial + "data: " + `{"type":"response.incomplete"}` + "\n\n", "truncated"},
		{"failure", beforeEnd + "data: " + `{"type":"response.failed"}` + "\n\n", "upstream_error"},
		{"refusal", start + "data: " + `{"type":"response.refusal.delta"}` + "\n\n", "refused"},
		{"wrongItem", strings.Replace(wire, `"item_id":"fc"`, `"item_id":"other"`, 1), "item_mismatch"},
		{"wrongResponse", strings.Replace(wire, `"response_id":"r"`, `"response_id":"other"`, 1), "response_mismatch"},
		{"wrongIndex", strings.Replace(wire, `"output_index":0`, `"output_index":1`, 1), "unexpected_index"},
		{"twoCalls", start + add + add, "unexpected_item"},
		{"duplicateDelta", partial + part1 + part2 + done, "invalid_tool_arguments"},
		{"unclosed", strings.ReplaceAll(wire, `7}"`, `7"`), "invalid_tool_arguments"},
		{"oversize", start + add + strings.Replace(part1, "3,", strings.Repeat(" ", 4097), 1), "arguments_too_large"},
		{"wrongArgs", beforeDone + strings.Replace(done, "7", "8", 1), "invalid_tool_arguments"},
		{"noArgsDone", beforeDone + itemDone + finish, "incomplete_item"},
		{"noItemDone", beforeItem + finish, "invalid_terminal_response"},
		{"badTerminal", beforeEnd + strings.Replace(finish, `"status":"completed"`, `"status":"failed"`, 1), "invalid_terminal_response"},
		{"terminalError", beforeEnd + strings.Replace(finish, `"output":`, `"error":{},"output":`, 1), "invalid_terminal_response"},
		{"swappedCall", beforeEnd + strings.Replace(finish, "cid", "other", 1), "terminal_item_mismatch"},
		{"twoItems", beforeEnd + strings.Replace(finish, item, item+","+item, 1), "invalid_terminal_response"},
		{"badEvent", beforeEnd + strings.Replace(finish, "event: response.completed", "event: response.failed", 1), "invalid_event"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			end := runtime.ModelEnd{State: "failed"}
			err := decodeResponses(t.Context(), strings.NewReader(tc.wire), &end, func(runtime.ModelDelta) error {
				t.Fatal("arguments emitted as text")
				return nil
			})
			if tc.code != "" {
				if err == nil || err.Error() != tc.code || end.Call != (runtime.ToolCall{}) || end.State == "completed" {
					t.Fatalf("want %s, got %v state=%s", tc.code, err, end.State)
				}
				return
			}
			if err != nil || end.State != "completed" || end.Call.ID != "cid" || end.Call.ArgumentFragments != 2 || end.Call.Arguments != `{"a":3,"b":7}` || !end.Usage.CacheKnown || end.Usage.CachedInput != 20 || end.Usage.Input != 101 {
				t.Fatalf("bad result: %+v error=%v", end, err)
			}
		})
	}
}

func TestResponsesWire(t *testing.T) {
	t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
	build := func(now time.Time, text string) []byte {
		m := &wireCapture{}
		a := runtime.NewAgent(m)
		if _, err := a.RunAgent(t.Context(), text, runtime.TurnContext{Now: now}, nil); err != nil {
			t.Fatal(err)
		}
		return m.bodies[0]
	}
	now := time.Date(2026, 1, 2, 0, 0, 0, 0, time.UTC)
	a, b := build(now, "alpha"), build(now.Add(time.Hour), "beta")
	boundary := bytes.Index(a, []byte("alpha"))
	if boundary <= 0 || bytes.Index(b, []byte("beta")) != boundary || !bytes.Equal(a[:boundary], b[:boundary]) ||
		bytes.Count(a, []byte("multiply_integers")) != 1 || bytes.Count(a, []byte("runtime_context=")) != 1 ||
		!bytes.Contains(a, []byte(`"parallel_tool_calls":false`)) || !bytes.Contains(a, []byte(`"store":false`)) {
		t.Fatal("unstable or unsafe tool request")
	}
	t.Logf("shared_bytes=%d sha256=%x tail_offset=%d", boundary, sha256.Sum256(a[:boundary]), bytes.Index(a, []byte("runtime_context=")))
	call := runtime.Message{Role: "assistant", Call: runtime.ToolCall{ID: "cid", Name: "test", Arguments: "{}", Continuation: "opaque"}}
	result := runtime.Message{Role: "tool", ToolCallID: "cid", Content: "result"}
	s := runtime.ModelSpec{ToolSpecs: []runtime.ToolSpec{{InputSchema: "{}"}}, Messages: []runtime.Message{call, result}, OutputMode: "tool_result_answer"}
	body, err := encodeRequest(s, true)
	var reply responsesBody
	if err != nil || json.Unmarshal(body, &reply) != nil || len(reply.Input) != 3 || reply.Choice != "none" || bytes.Count(body, []byte("opaque")) != 1 ||
		bytes.Count(body, []byte(`"call_id":"cid"`)) != 2 || !bytes.Contains(body, []byte(`"type":"function_call_output"`)) {
		t.Fatal("invalid call/result wire")
	}
	for _, messages := range [][]runtime.Message{{call}, {result}, {call, result, {Role: "user", Content: "new"}}} {
		s.Messages = messages
		if _, err := encodeRequest(s, true); err == nil {
			t.Fatal("orphan or stale continuation")
		}
	}
}

func TestResponsesText(t *testing.T) {
	const start = "data: " + `{"type":"response.created","response":{"id":"r","model":"m"}}` + "\n\n"
	const add = "data: " + `{"type":"response.output_item.added","output_index":0,"item":{"type":"message","id":"msg","role":"assistant"}}` + "\n\n"
	const part = "data: " + `{"type":"response.output_text.delta","item_id":"msg","output_index":0,"content_index":0,"delta":"42"}` + "\n\n"
	const textEnd = "data: " + `{"type":"response.output_text.done","item_id":"msg","output_index":0,"content_index":0,"text":"42"}` + "\n\n"
	const item = `{"id":"msg","type":"message","status":"completed","role":"assistant","content":[{"type":"output_text","text":"42"}]}`
	const itemEnd = "data: " + `{"type":"response.output_item.done","output_index":0,"item":` + item + `}` + "\n\n"
	const finish = "data: " + `{"type":"response.completed","response":{"id":"r","model":"m","status":"completed","output":[` + item + `]}}` + "\n\n"
	const wire = start + add + part + textEnd + itemEnd + finish
	for _, tc := range []struct {
		name, wire, code string
		emit             func(runtime.ModelDelta) error
	}{
		{"complete", wire, "", nil},
		{"unverified", wire, "stream_unverified", func(runtime.ModelDelta) error { return nil }},
		{"sink", wire, "sink_error", func(runtime.ModelDelta) error { return &runtime.ModelError{Code: "broken_pipe"} }},
		{"partial", start + add + part, "interrupted", nil},
		{"wrongDelta", strings.Replace(wire, "42", "24", 1), "text_mismatch", nil},
		{"wrongModel", strings.ReplaceAll(wire, `"model":"m"`, `"model":"other"`), "invalid_response_start", nil},
		{"missingTerminal", start + add + part + textEnd + itemEnd, "interrupted", nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			end := runtime.ModelEnd{ModelReply: runtime.ModelReply{Model: "m", Usage: runtime.Usage{State: "unknown"}}}
			err := decodeResponses(t.Context(), strings.NewReader(tc.wire), &end, tc.emit)
			if tc.code != "" {
				if err == nil || err.Error() != tc.code || end.State == "completed" {
					t.Fatalf("want %s got %v", tc.code, err)
				}
			} else if err != nil || end.Text != "42" || end.FinishReason != "stop" || end.Usage.State != "unknown" || end.Usage.CacheKnown {
				t.Fatalf("wrong reply or usage: %+v %v", end, err)
			}
		})
	}
}

func TestResponsesTailIsolation(t *testing.T) {
	t.Setenv("HISUDA_DEV_TOOLS", "multiply_integers")
	now := time.Date(2026, 1, 2, 0, 0, 0, 0, time.UTC)
	build := func(zone, version, recall string) []byte {
		m := &wireCapture{}
		a := runtime.NewAgent(m)
		old := runtime.TurnContext{Now: now, Recall: []runtime.RecallItem{{Source: "original", Text: "old-value"}}}
		if _, err := a.RunAgent(t.Context(), "fact", old, nil); err != nil {
			t.Fatal(err)
		}
		data := runtime.TurnContext{Now: now, Zone: zone, Task: &runtime.TaskSnapshot{Version: version, Text: "task"}, Recall: []runtime.RecallItem{{Source: "current", Text: recall}}}
		if _, err := a.RunAgent(t.Context(), "follow-up", data, nil); err != nil {
			t.Fatal(err)
		}
		return m.bodies[1]
	}
	base := build("UTC", "v1", "one")
	marker := []byte("runtime_context=")
	offset := bytes.Index(base, marker)
	for _, test := range []struct {
		value string
		body  []byte
	}{
		{"Asia/Taipei", build("Asia/Taipei", "v1", "one")},
		{"v2", build("UTC", "v2", "one")},
		{"two", build("UTC", "v1", "two")},
	} {
		if offset < 0 || bytes.Index(test.body, marker) != offset || !bytes.Equal(base[:offset], test.body[:offset]) ||
			bytes.Count(test.body, marker) != 1 || bytes.Contains(test.body, []byte("old-value")) ||
			bytes.Index(test.body, []byte(test.value)) <= offset || bytes.Equal(base, test.body) {
			t.Fatalf("failed to isolate %s", test.value)
		}
	}
}
