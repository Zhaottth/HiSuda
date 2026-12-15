package runtime_test

import (
	"context"
	"os"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
)

func TestT0201(t *testing.T) {
	if os.Getenv("HISUDA_LIVE") != "T02.01" {
		t.Skip("blocked: requires HISUDA_LIVE=T02.01 and a dedicated OpenAI test key")
	}
	req, err := runtime.NewDevRequest("List every integer from 1 through 60 in ascending order separated by spaces. Output only the numbers.")
	if err != nil {
		t.Fatal(err)
	}
	var model runtime.ModelInterface = providers.OpenAI{}
	var parts strings.Builder
	var first, last time.Time
	var item string
	n := 0
	start := time.Now()
	end, err := model.Stream(t.Context(), req, func(d runtime.ModelDelta) error {
		if n == 0 {
			first = d.At
			item = d.ItemID
		}
		if d.Index != 0 || d.ItemID != item || d.Text == "" || d.At.Before(last) {
			t.Error("invalid delta")
		}
		last = d.At
		n++
		parts.WriteString(d.Text)
		return nil
	})
	t.Logf("request=%s provider=%s completion=%s model=%s state=%s finish=%s usage=%+v fragments=%d reads=%d first=%s last=%s first_latency=%s elapsed=%s", end.RequestID, end.ProviderRequestID, end.CompletionID, end.Model, end.State, end.FinishReason, end.Usage, n, end.TextReads, first.Format(time.RFC3339Nano), last.Format(time.RFC3339Nano), first.Sub(start), time.Since(start))
	if err != nil {
		t.Fatal(err)
	}
	if end.State != "completed" || end.FinishReason != "stop" || end.RequestID == "" || end.ProviderRequestID == "" || end.CompletionID != item || !strings.HasPrefix(end.Model, runtime.DevModel) || end.TextReads < 2 || n < 2 || end.Fragments != n || end.First != first || end.Last != last || !last.After(first) || end.Text != parts.String() {
		t.Fatal("missing stream evidence")
	}
	fields := strings.Fields(end.Text)
	if len(fields) != 60 {
		t.Fatal("unexpected answer length")
	}
	for i, v := range fields {
		if v != strconv.Itoa(i+1) {
			t.Fatalf("unexpected number at position %d", i+1)
		}
	}
}

func TestStreamPreCanceled(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	req, err := runtime.NewDevRequest("hello")
	if err != nil {
		t.Fatal(err)
	}
	end, err := (providers.OpenAI{}).Stream(ctx, req, func(runtime.ModelDelta) error { t.Error("unexpected output"); return nil })
	if err == nil || end.State != "canceled" || end.Usage.State != "unknown" {
		t.Fatal("expected canceled")
	}
}
