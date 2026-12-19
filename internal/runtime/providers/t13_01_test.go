package providers

import (
	"bytes"
	"fmt"
	"testing"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

func TestT1301(t *testing.T) {
	s := runtime.ModelSpec{ModelRef: runtime.DevModel, OutputLimit: 512, ToolSpecs: []runtime.ToolSpec{{Name: "read", InputSchema: `{"type":"object"}`}},
		Messages: []runtime.Message{{Role: "user", Content: "中英文 long"}, {Role: "assistant", Call: runtime.ToolCall{ID: "call_A", Name: "read", Arguments: "{}"}}, {Role: "tool", ToolCallID: "call_A", Content: "result"}, {Role: "user", Content: "next"}}}
	wire := func() []byte {
		b, e := encodeRequest(s, false)
		if e != nil {
			t.Fatal(e)
		}
		return b
	}
	var first []byte
	for i := 0; i < 100; i++ {
		s.Messages[3].Content = fmt.Sprintf("next\n\nruntime_context=%03d", i)
		b := wire()
		if i == 0 {
			first = b
			continue
		}
		if !bytes.Equal(b[:bytes.Index(b, []byte("runtime_context="))+16], first[:bytes.Index(first, []byte("runtime_context="))+16]) {
			t.Fatal("changed prefix")
		}
	}
	common := func(b []byte) int {
		i := 0
		for i < len(b) && i < len(first) && b[i] == first[i] {
			i++
		}
		return i
	}
	normal := common(wire())
	s.Messages[3].Content = "next"
	s.Messages = append(s.Messages, runtime.Message{Role: "assistant", Content: "ok"}, runtime.Message{Role: "user", Content: "new\n\nruntime_context=now"})
	if bytes.Count(wire(), []byte("runtime_context=")) != 1 {
		t.Fatal("tail retained")
	}
	s.ToolSpecs[0].Name = "other"
	restricted := common(wire())
	if restricted >= normal {
		t.Fatal("catalog not rebuilt")
	}
	t.Log("dynamic offset, common bytes, changed catalog", bytes.Index(first, []byte("runtime_context=")), normal, restricted)
	s.Messages = append(s.Messages[:2], s.Messages[3:]...)
	if _, e := encodeRequest(s, false); e == nil {
		t.Fatal("unpaired call")
	}
}
