package runtime_test

import (
	"bytes"
	"context"
	"crypto/rand"
	"fmt"
	"io"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
)

func TestT0301(t *testing.T) {
	t.Run("state", checkAgentState)
	if os.Getenv("HISUDA_LIVE") != "T03.01" {
		t.Skip("blocked: requires HISUDA_LIVE=T03.01 and a dedicated OpenAI test key")
	}
	// The second prompt contains no hint of the randomly generated value.
	var nonce [8]byte
	rand.Read(nonce[:])
	fact := fmt.Sprintf("%x", nonce)
	a := runtime.NewAgent(providers.OpenAI{})
	var streamed strings.Builder
	for i, prompt := range []string{
		"The label of my sample is " + fact + ". Remember it for my next question. Reply only ACK.",
		"What was my sample label? Repeat the exact label three times separated by spaces, nothing else.",
	} {
		var emit func(runtime.ModelDelta) error
		if i == 1 {
			emit = func(d runtime.ModelDelta) error { streamed.WriteString(d.Text); return nil }
		}
		start := time.Now()
		ends, err := a.RunAgent(t.Context(), prompt, runtime.TurnContext{}, emit)
		for _, e := range ends {
			t.Logf("turn=%d request=%s provider=%s model=%s finish=%s usage=%+v fragments=%d reads=%d first=%s elapsed=%s", i+1, e.RequestID, e.ProviderRequestID, e.Model, e.FinishReason, e.Usage, e.Fragments, e.TextReads, e.First.Format(time.RFC3339Nano), time.Since(start))
		}
		if err != nil || len(ends) != 1 {
			t.Fatalf("turn %d: requests=%d error=%v", i+1, len(ends), err)
		}
		e := ends[0]
		if e.ProviderRequestID == "" || e.CompletionID == "" || !strings.HasPrefix(e.Model, runtime.DevModel) || e.FinishReason != "stop" {
			t.Fatal("missing live reply evidence")
		}
		if i == 0 && strings.TrimSpace(e.Text) != "ACK" {
			t.Fatal("unexpected acknowledgement")
		}
		if i == 1 && (strings.Join(strings.Fields(e.Text), " ") != strings.TrimSpace(strings.Repeat(fact+" ", 3)) || streamed.String() != e.Text || e.TextReads < 2) {
			t.Fatal("failed to recall random label in real stream")
		}
	}
	h := a.History()
	if len(h) != 4 || h[0].InputSeq != 1 || h[2].InputSeq != 2 || h[1].RequestID == h[3].RequestID || h[3].Message.Content != streamed.String() {
		t.Fatal("invalid history")
	}
	t.Log("random label recalled across Complete and Stream")
}

// Local state transitions only. This double is never used for live acceptance.
type recordModel struct {
	runtime.ModelInterface
	requests []runtime.ModelSpec
	fail     bool
}

func (m *recordModel) Complete(ctx context.Context, r *runtime.ModelRequest) (runtime.ModelReply, error) {
	s, err := r.Claim()
	if err != nil {
		return runtime.ModelReply{}, err
	}
	m.requests = append(m.requests, s)
	reply := runtime.ModelReply{RequestID: s.RequestID, Text: "ok", FinishReason: "stop"}
	if m.fail {
		return reply, &runtime.ModelError{Code: "upstream_error"}
	}
	return reply, nil
}

func TestAgentBoundaries(t *testing.T) { checkAgentState(t) }

func checkAgentState(t *testing.T) {
	reader, writer := io.Pipe()
	defer reader.Close()
	go func() {
		io.WriteString(writer, "incomplete input")
		writer.CloseWithError(io.ErrUnexpectedEOF)
	}()
	partial := &recordModel{}
	if runtime.Chat(reader, io.Discard, io.Discard, partial, false, true) != 2 || len(partial.requests) > 0 {
		t.Fatal("sent partial input from broken pipe")
	}
	m := &recordModel{fail: true}
	a := runtime.NewAgent(m)
	run := func(text string, data runtime.TurnContext) error {
		_, err := a.RunAgent(t.Context(), text, data, nil)
		return err
	}
	if run("first", runtime.TurnContext{}) == nil || len(a.History()) != 1 {
		t.Fatal("failed input lost or fake answer")
	}
	m.fail = false
	if err := run("second", runtime.TurnContext{}); err != nil {
		t.Fatal(err)
	}
	ids := m.requests[1].InputIDs
	if len(ids) != 2 || ids[0] != m.requests[0].InputIDs[0] || ids[1] == ids[0] || a.History()[1].InputSeq != 2 ||
		m.requests[1].Messages[2].Content != "first" {
		t.Fatal("lost input association")
	}
	h := a.History()
	h[0].Message.Content = "edited"
	if a.History()[0].Message.Content != "first" {
		t.Fatal("mutable history")
	}
	if err := run(" ", runtime.TurnContext{}); err == nil || len(a.History()) != 3 {
		t.Fatal("accepted invalid input")
	}
	oversized := runtime.TurnContext{Task: &runtime.TaskSnapshot{Version: "v1", Text: strings.Repeat("x", 16384)}}
	if err := run("third", oversized); err == nil || err.Error() != "context_capacity_exceeded" || len(m.requests) != 2 || len(a.History()) != 4 {
		t.Fatal("over-capacity request sent or history lost")
	}
	for i := 4; i <= 8; i++ {
		if err := run("more", runtime.TurnContext{}); err != nil {
			t.Fatal(err)
		}
	}
	if err := run("extra", runtime.TurnContext{}); err == nil || err.Error() != "turn_limit_exceeded" || len(m.requests) != 7 {
		t.Fatal("turn budget bypass")
	}
	for _, tc := range []struct {
		session     bool
		input       string
		turns, code int
	}{
		{false, "a\nb\n", 1, 0}, {true, "a\r\nb", 2, 0}, {true, strings.Repeat("x", 1024) + "\r\n", 1, 0},
		{true, "", 0, 2}, {true, " \n", 0, 2}, {true, strings.Repeat("x", 1025) + "\n", 0, 2},
	} {
		m := &recordModel{}
		var out, log bytes.Buffer
		code := runtime.Chat(strings.NewReader(tc.input), &out, &log, m, false, tc.session)
		if code != tc.code || len(m.requests) != tc.turns || out.String() != strings.Repeat("ok\n", tc.turns) {
			t.Fatalf("CLI code=%d turns=%d", code, len(m.requests))
		}
	}
}
