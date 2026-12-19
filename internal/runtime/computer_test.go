package runtime

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
)

func TestComputerTools(t *testing.T) {
	f := "12ab34cd"
	for _, tc := range []struct {
		name, args string
		ok         bool
	}{
		{"click", `{"frame_id":"12ab34cd","x":0,"y":1079}`, true},
		{"drag", `{"frame_id":"12ab34cd","x":1,"y":2,"to_x":20,"to_y":36}`, true},
		{"double_click", `{"frame_id":"12ab34cd","x":1920,"y":0}`, false},
		{"click", `{"frame_id":"12ab34cd","x":3}`, false},
		{"click", `{"frame_id":"12ab34cd","x":2,"x":1,"y":3}`, false},
		{"scroll", `{"frame_id":"12ab34cd","x":10,"y":9,"direction":"up"}`, true},
		{"type", `{"frame_id":"expired","text":"hello"}`, false},
		{"type", `{"frame_id":"12ab34cd","text":"hello 世界"}`, true},
		{"type", `{"frame_id":"12ab34cd","text":"x\n"}`, false},
		{"key", `{"frame_id":"12ab34cd","key":"Ctrl+L"}`, true},
		{"key", `{"frame_id":"12ab34cd","key":"Meta+Escape"}`, false},
		{"key", `{"frame_id":"12ab34cd","key":"Enter","device":"other"}`, false},
		{"screenshot", `{"frame_id":"12ab34cd"}`, true},
		{"wait", `{"frame_id":"12ab34cd","ms":500000}`, false},
	} {
		_, e := decodeComputer(ToolCall{Name: "computer_" + tc.name, Arguments: tc.args}, f)
		if (e == nil) != tc.ok {
			t.Errorf("%s %s %v", tc.name, tc.args, e)
		}
	}
	specs := ComputerTools(f)
	if len(specs) != 9 {
		t.Fatal("missing tools")
	}
	for _, s := range specs {
		if !json.Valid([]byte(s.InputSchema)) || !strings.Contains(s.InputSchema, f) {
			t.Error(s.Name)
		}
	}
}
func TestComputerDispatch(t *testing.T) {
	request := `{"task_description":"打开浏览器并输入 hello","actions":[{"op":"start","mode":"computer"}],"reply":"收到"}`
	if _, e := (taskActionScope{}).decode(request); e == nil {
		t.Fatal("ungranted")
	}
	if _, e := (taskActionScope{Computer: true}).decode(request); e != nil {
		t.Fatal(e)
	}
}

func TestComputerBoundary(t *testing.T) {
	// 只读会话即使携带工具也不能提权。触及上限时不得再访问设备。
	for _, purpose := range []string{"work", "skydive"} {
		_, e := RunVisualTurn(context.Background(), nil, ModelSpec{Purpose: purpose, Observation: &ScreenObservation{}, InputIDs: []string{"a"}, Messages: []Message{{Role: "user", Content: "view"}}, RequestID: "unsafe", ToolSpecs: ComputerTools("abc12345")})
		if e == nil || e.Error() != "invalid_visual_scope" {
			t.Fatal(purpose, e)
		}
	}
	c := computerTurn{step: ComputerLimit}
	if e := c.project(context.Background(), &ModelSpec{Purpose: "work", InputIDs: []string{"one"}, RequestID: "end", Messages: make([]Message, 2)}); e == nil || e.Error() != "computer_step_limit" {
		t.Fatal(e)
	}
	for _, action := range []string{
		`[{"op":"start","mode":"computer","target_bot_id":"b"}]`,
		`[{"op":"start","mode":"computer","goal":"replace"}]`,
		`[{"op":"start","mode":"computer"},{"op":"start"}]`,
	} {
		if _, e := (taskActionScope{Computer: true}).decode(`{"task_description":"桌面","actions":` + action + `,"reply":"收到"}`); e == nil {
			t.Fatal("scope changed", action)
		}
	}
}

// 只有已授权的下一条单聊才应提示当前桌面，普通模式不得隐式升级。
func TestComputerSkyIntent(t *testing.T) {
	for _, tc := range []struct {
		computer, armed, group, expect bool
		n                              int
	}{
		{true, true, false, true, 1}, {true, false, false, false, 1}, {true, true, true, false, 1}, {false, true, false, false, 1}, {true, true, false, false, 2},
	} {
		m := dmManifest{Computer: tc.computer, SkydiveArmed: tc.armed, Sources: make([]string, tc.n)}
		m.Source.Group = tc.group
		tool := TaskActionTool()
		if err := m.scopeDecision(&tool); err != nil {
			t.Fatal(err)
		}
		if strings.Contains(tool.Description, "enabled Skydive") != tc.expect || strings.Contains(tool.InputSchema, "computer") != (tc.computer && !tc.group && tc.n == 1) {
			t.Fatalf("incorrect computer scope %+v", tc)
		}
	}
}

func TestComputerCoordMappingAndProfiles(t *testing.T) {
	if p := ResolveComputerModelProfile("hy4-flash", ComputerProfile); p.Coords != CoordPhysical1920x1080 {
		t.Fatalf("expected physical for hy4-flash, got %+v", p)
	}
	if p := ResolveComputerModelProfile("qwen2.5-vl-72b", "computer.qwen.v1"); p.Coords != CoordNormalized1000 {
		t.Fatalf("expected normalized for qwen, got %+v", p)
	}
	if p := ResolveComputerModelProfile("custom-vision", "computer.norm1000.v1"); p.Coords != CoordNormalized1000 {
		t.Fatalf("expected normalized for norm1000 profile, got %+v", p)
	}

	// Physical mode bounds
	if x, y, err := MapComputerCoords(1919, 1079, CoordPhysical1920x1080); err != nil || x != 1919 || y != 1079 {
		t.Fatalf("unexpected physical valid: %d,%d %v", x, y, err)
	}
	if _, _, err := MapComputerCoords(1920, 500, CoordPhysical1920x1080); err == nil {
		t.Fatal("expected out-of-bounds physical x=1920 to fail")
	}

	// Normalized 0..1000 mapping
	if x, y, err := MapComputerCoords(500, 500, CoordNormalized1000); err != nil || x != 960 || y != 540 {
		t.Fatalf("expected (960,540), got (%d,%d) err=%v", x, y, err)
	}
	if x, y, err := MapComputerCoords(1000, 1000, CoordNormalized1000); err != nil || x != 1919 || y != 1079 {
		t.Fatalf("expected (1919,1079), got (%d,%d) err=%v", x, y, err)
	}
	if x, y, err := MapComputerCoords(0, 0, CoordNormalized1000); err != nil || x != 0 || y != 0 {
		t.Fatalf("expected (0,0), got (%d,%d) err=%v", x, y, err)
	}
	if _, _, err := MapComputerCoords(1001, 500, CoordNormalized1000); err == nil {
		t.Fatal("expected normalized x=1001 to fail")
	}
	if _, _, err := MapComputerCoords(-1, 500, CoordNormalized1000); err == nil {
		t.Fatal("expected normalized x=-1 to fail")
	}

	// Drag tool call normalization
	dragCall := ToolCall{ID: "c1", Name: "computer_drag", Arguments: `{"frame_id":"12ab34cd","x":100,"y":200,"to_x":500,"to_y":1000}`}
	norm, err := NormalizeComputerToolCall(dragCall, CoordNormalized1000)
	if err != nil {
		t.Fatalf("normalize drag failed: %v", err)
	}
	act, err := decodeComputer(norm, "12ab34cd")
	if err != nil {
		t.Fatalf("decode normalized drag failed: %v", err)
	}
	if act.X != 192 || act.Y != 216 || act.ToX != 960 || act.ToY != 1079 {
		t.Fatalf("unexpected mapped drag coords: %+v", act)
	}
}
