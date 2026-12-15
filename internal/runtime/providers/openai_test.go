package providers

import (
	"context"
	"errors"
	"io"
	"strings"
	"testing"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

// Parser contracts only. Live acceptance is TestT0201.
func TestStreamBoundaries(t *testing.T) {
	const part = "data: " + `{"id":"a","model":"m","choices":[{"index":0,"delta":{"content":"Hi"}}]}` + "\r\n\r\n"
	const finish = "data: " + `{"id":"a","model":"m","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}` + "\n\n"
	const done = "data: [DONE]\n\n"
	for _, tc := range []struct {
		name, wire, code string
		fragments        int
	}{
		{"buffered", part + part + finish + done, "stream_unverified", 2},
		{"missingDone", part + finish, "interrupted", 1},
		{"missingStop", part + done, "interrupted", 1},
		{"incompleteEvent", part + finish + strings.TrimSuffix(done, "\n"), "interrupted", 1},
		{"truncated", part + strings.Replace(finish, "stop", "length", 1) + done, "truncated", 1},
		{"refused", strings.Replace(part, "content", "refusal", 1) + finish + done, "refused", 0},
		{"filter", strings.Replace(finish, "stop", "content_filter", 1) + done, "refused", 0},
		{"tool", strings.Replace(part, `"content":"Hi"`, `"tool_calls":[{"function":{"arguments":"{"}}]`, 1), "tools_disabled", 0},
		{"item", part + strings.Replace(finish, `"a"`, `"b"`, 1), "item_mismatch", 1},
		{"index", strings.Replace(part, ":0", ":1", 1), "unexpected_index", 0},
		{"afterStop", finish + part, "unexpected_choice", 0},
		{"eventError", "data: {\"error\":{}}\n\n", "upstream_error", 0},
		{"empty", finish + done, "empty_response", 0},
		{"invalidUTF8", "data: \xff\n\n", "invalid_event", 0},
		{"frameLimit", "data: " + strings.Repeat("x", 65536), "interrupted", 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			end := runtime.ModelEnd{State: "failed"}
			end.Usage.State = "unknown"
			var output strings.Builder
			err := decodeStream(t.Context(), strings.NewReader(tc.wire), &end, func(d runtime.ModelDelta) error {
				output.WriteString(d.Text)
				return nil
			})
			var e *runtime.ModelError
			if !errors.As(err, &e) || e.Code != tc.code || end.State == "completed" || output.String() != strings.Repeat("Hi", tc.fragments) || end.Usage.State != "unknown" {
				t.Fatalf("expected %s, got %v state=%s fragments=%d", tc.code, err, end.State, end.Fragments)
			}
		})
	}
}

func TestStreamBrokenPipe(t *testing.T) {
	reader, writer := io.Pipe()
	defer reader.Close()
	go func() {
		defer writer.CloseWithError(io.ErrUnexpectedEOF)
		io.WriteString(writer, "data: "+`{"id":"a","model":"m","choices":[{"index":0,"delta":{"content":"1"}}]}`+"\n\n")
	}()
	end := runtime.ModelEnd{}
	err := decodeStream(t.Context(), reader, &end, func(runtime.ModelDelta) error { return nil })
	if err == nil || end.Fragments != 1 || end.State != "interrupted" {
		t.Fatal("pipe interruption lost")
	}
}

func TestRevokeAfterDecode(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	end := runtime.ModelEnd{State: "completed", ModelReply: runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "cid"}}}
	cancel()
	var err error
	finishRequest(ctx, &end, &err)
	if err != nil || end.State != "completed" || end.Call.ID != "cid" {
		t.Fatal("revocation masked sealed tool call", err)
	}
	end.State = "interrupted"
	finishRequest(ctx, &end, &err)
	if err == nil || end.State != "canceled" {
		t.Fatal("interrupted request lost cancellation")
	}
}
