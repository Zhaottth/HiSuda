package providers

import (
	"testing"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

// 这里只用互不相同的合成值。无单独档案、错用途或伪连续流均须在预占前拒绝。
func TestSkydiveIsolation(t *testing.T) {
	t.Setenv("HISUDA_HUNYUAN_WORK_KEY", "synthetic-work")
	t.Setenv("HISUDA_COMPUTER_MODEL", "hy4-flash")
	t.Setenv("HISUDA_SKYDIVE", "tencent:sky")
	s := runtime.ModelSpec{Purpose: "skydive", ModelConfigVersion: runtime.SkyProfile, Account: runtime.DevAccount("tencent:sky"), Observation: &runtime.ScreenObservation{}}
	for _, key := range []string{"", "synthetic-work"} {
		t.Setenv("HISUDA_HUNYUAN_SKYDIVE_KEY", key)
		if v := HunyuanComputer(); v == nil || v.SkydiveReady() || v.ValidateModel(s) == nil {
			t.Fatal("credential reuse")
		}
	}
	t.Setenv("HISUDA_HUNYUAN_SKYDIVE_KEY", "synthetic-sky")
	t.Setenv("HISUDA_HUNYUAN_WORK_KEY", "")
	v := HunyuanComputer()
	if v == nil || !v.SkydiveReady() || v.Work != nil || v.ValidateModel(s) != nil {
		t.Fatal("independent route")
	}
	s.Observation.Continuous = true
	if v.ValidateModel(s) == nil {
		t.Fatal("false streaming")
	}
	s.Observation.Continuous = false
	s.Purpose = "work"
	if v.ValidateModel(s) == nil {
		t.Fatal("wrong purpose")
	}
	s.Purpose = "skydive"
	s.Account = runtime.DevAccount("synthetic-work")
	if v.ValidateModel(s) == nil {
		t.Fatal("wrong reference")
	}
}
