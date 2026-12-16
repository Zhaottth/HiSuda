package runtime

import (
	"strings"
	"testing"
)

func TestPredictionText(t *testing.T) {
	for _, tt := range []struct{ body, reason string }{
		{`{"suggestion":"那下雨时去哪里呀？"}`, "ready"},
		{`{"suggestion":"What about Sunday?"}`, "ready"},
		{`{"suggestion":null}`, "no_suggestion"},
		{`{"suggestion":"ok?","suggestion":null}`, "invalid_output"},
		{`{"suggestion":"ok?","tool":"x"}`, "invalid_output"},
		{`{"suggestion":""}`, "invalid_output"},
		{`{"suggestion":["why?"]}`, "invalid_output"},
		{`{"suggestion":"a\nb?"}`, "invalid_output"},
		{`{"suggestion":"` + strings.Repeat("长", 48) + `？"}`, "invalid_output"},
		{`{"suggestion":"我要确认付款吗？"}`, "unsafe"},
		{`{"suggestion":"删掉还是删除？"}`, "unsafe"},
		{`{"suggestion":"https://example.org?"}`, "unsafe"},
		{`{"suggestion":"<img>?"}`, "unsafe"},
		{`{"suggestion":"帮我下单吗？"}`, "unsafe"},
		{`{"suggestion":"can you send it?"}`, "unsafe"},
		{`{"suggestion":"Can you buy this?"}`, "unsafe"},
		{`{"suggestion":"ما أفضل وقت؟"}`, "ready"},
		{`{"suggestion":"要去吗？何时去？"}`, "unsafe"},
		{`{"suggestion":"Code 123456?"}`, "unsafe"},
		{`{"suggestion":null}{}`, "invalid_output"},
	} {
		v, why := predictionText(tt.body)
		if why != tt.reason || (v != "") != (why == "ready") {
			t.Errorf("want %s, got %s", tt.reason, why)
		}
	}
}
