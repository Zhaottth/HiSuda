package runtime_test

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
)

func TestT0101(t *testing.T) {
	if os.Getenv("HISUDA_LIVE") != "T01.01" {
		t.Skip("blocked: live OpenAI test requires HISUDA_LIVE=T01.01 and a dedicated test key")
	}
	const prompt = "What is 17 + 25? Reply with only the number."
	req, err := runtime.NewDevRequest(prompt)
	if err != nil {
		t.Fatal(err)
	}
	var model runtime.ModelInterface = providers.OpenAI{}
	start := time.Now()
	r, err := model.Complete(t.Context(), req)
	t.Logf("request=%s provider=%s completion=%s model=%s finish=%s usage=%+v elapsed=%s", r.RequestID, r.ProviderRequestID, r.CompletionID, r.Model, r.FinishReason, r.Usage, time.Since(start))
	if err != nil {
		t.Fatal(err)
	}
	if r.RequestID == "" || r.ProviderRequestID == "" || r.CompletionID == "" || !strings.HasPrefix(r.Model, runtime.DevModel) || r.FinishReason != "stop" || strings.TrimSpace(r.Text) != "42" || (r.Usage.State != "confirmed" && r.Usage.State != "unknown") {
		t.Fatal("unexpected live answer or metadata")
	}
	t.Log("17 + 25 -> 42")
}

func TestDevBoundaries(t *testing.T) {
	path := filepath.Join(t.TempDir(), "dev.toml")
	if _, err := runtime.ReadDevConfig(path); err == nil {
		t.Fatal("accepted missing file")
	}
	cfg := "[models]\nconfig_version = \"openai-astra-chat-low-v1\"\nkey_ref = \"env:HISUDA_OPENAI_TEST_KEY\"\n"
	for _, s := range []string{cfg, strings.ReplaceAll(cfg, "\n", "\r\n"), cfg + "url = \"elsewhere\"", strings.ReplaceAll(cfg, "HISUDA_OPENAI_TEST_KEY", "OTHER")} {
		if err := os.WriteFile(path, []byte(s), 0600); err != nil {
			t.Fatal(err)
		}
		valid := strings.ReplaceAll(s, "\r\n", "\n") == cfg
		if _, err := runtime.ReadDevConfig(path); (err == nil) != valid {
			t.Fatal("unexpected config acceptance")
		}
	}
	for _, v := range []string{" ", strings.Repeat("x", runtime.MaxInputBytes+1), "\xff"} {
		if _, err := runtime.NewDevRequest(v); err == nil {
			t.Fatal("invalid input accepted")
		}
	}
	t.Setenv(runtime.DevKey, "")
	model := providers.OpenAI{}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	past, stop := context.WithDeadline(t.Context(), time.Now().Add(-time.Second))
	defer stop()
	for code, c := range map[string]context.Context{"missing_test_key": t.Context(), "canceled": ctx, "total_timeout": past} {
		req, err := runtime.NewDevRequest("hello")
		if err != nil {
			t.Fatal(err)
		}
		duplicate := *req
		for _, want := range []string{code, "invalid_permit"} {
			r, err := model.Complete(c, req)
			req = &duplicate
			var e *runtime.ModelError
			if !errors.As(err, &e) || e.Code != want || r.Usage.State != "unknown" {
				t.Fatalf("want %s, got %v", want, err)
			}
		}
	}
}
