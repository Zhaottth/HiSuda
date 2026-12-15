package providers

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

// Use the adapter's actual JSON type and encoding for prefix comparisons.
// Only synthetic text enters this local byte-level check.
type wireCapture struct {
	runtime.ModelInterface
	bodies [][]byte
}

func (m *wireCapture) Complete(ctx context.Context, req *runtime.ModelRequest) (runtime.ModelReply, error) {
	s, err := req.Claim()
	if err != nil {
		return runtime.ModelReply{}, err
	}
	b, err := json.Marshal(chatBody{Model: s.ModelRef, Messages: s.Messages, Reasoning: "low", Limit: s.OutputLimit})
	m.bodies = append(m.bodies, b)
	return runtime.ModelReply{RequestID: s.RequestID, Text: "ok", FinishReason: "stop"}, err
}

func TestT0301(t *testing.T) { TestContextWire(t) }

func TestContextWire(t *testing.T) {
	const marker = "runtime_context="
	first := time.Date(2026, 1, 2, 3, 4, 5, 0, time.UTC)
	build := func(last string, now time.Time) [][]byte {
		m := &wireCapture{}
		a := runtime.NewAgent(m)
		data := runtime.TurnContext{Now: first, Task: &runtime.TaskSnapshot{Version: "version-A", Text: "task-A"}, Recall: []runtime.RecallItem{{Source: "src-A", Text: "recall-A"}}}
		if _, err := a.RunAgent(t.Context(), "fact", data, nil); err != nil {
			t.Fatal(err)
		}
		if _, err := a.RunAgent(t.Context(), last, runtime.TurnContext{Now: now}, nil); err != nil {
			t.Fatal(err)
		}
		for _, e := range a.History() {
			if bytes.Contains([]byte(e.Message.Content), []byte(marker)) {
				t.Fatal("tail in history")
			}
		}
		return m.bodies
	}
	a := build("question-A", first.Add(time.Hour))
	b := build("question-B", first.Add(2*time.Hour))
	if !bytes.Equal(a[0], b[0]) {
		t.Fatal("unstable encoding")
	}
	tail := bytes.Index(a[0], []byte(marker))
	if tail < 0 || bytes.Count(a[0], []byte(marker)) != 1 || bytes.Count(a[1], []byte(marker)) != 1 || bytes.Count(a[1], []byte("fact")) != 1 {
		t.Fatal("duplicate or missing tail/input")
	}
	for _, field := range []string{"2026-01-02T03:04:05", "UTC", "version-A", "task-A", "recall-A", "src-A"} {
		p := []byte(field)
		if bytes.Count(a[0], p) != 1 || bytes.Index(a[0], p) < tail || (field != "UTC" && bytes.Contains(a[1], p)) {
			t.Fatalf("misplaced field %s", field)
		}
	}
	var body chatBody
	if json.Unmarshal(a[1], &body) != nil || len(body.Messages) != 5 || body.Messages[0].Role != "system" || body.Messages[1].Role != "system" || body.Messages[2].Content != "fact" || body.Messages[3].Content != "ok" || body.Messages[4].Role != "user" {
		t.Fatal("projection order")
	}
	common := 0
	for common < len(a[1]) && common < len(b[1]) && a[1][common] == b[1][common] {
		common++
	}
	static := bytes.Index(a[0], []byte(`{"role":"user"`))
	if static <= 0 || !bytes.Equal(a[0][:static], a[1][:static]) || common != bytes.Index(a[1], []byte("question-A"))+len("question-") || bytes.Index(a[1], []byte(marker)) < common {
		t.Fatal("unexpected prefix difference")
	}
	t.Logf("static_bytes=%d sha256=%x shared_bytes=%d tail_offsets=%d,%d", static, sha256.Sum256(a[0][:static]), common, tail, bytes.Index(a[1], []byte(marker)))
}
