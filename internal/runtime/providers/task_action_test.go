package providers

import (
	"bytes"
	"encoding/json"
	"slices"
	"strings"
	"testing"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

func TestTaskActionResponses(t *testing.T) {
	tool := runtime.TaskActionTool()
	// 同一请求保留两个问题，不增补分类提示或单独控制工具。
	spec := runtime.ModelSpec{ModelRef: runtime.DevModel, OutputLimit: 512, ToolSpecs: []runtime.ToolSpec{tool},
		Messages: []runtime.Message{{Role: "user", Content: "报告写到哪了？"}, {Role: "user", Content: "引用了哪些资料？"}}}
	wire, err := encodeResponses(spec)
	if err != nil {
		t.Fatal(err)
	}
	var body struct {
		responsesBody
		Input json.RawMessage `json:"input"`
	}
	if err := json.Unmarshal(wire, &body); err != nil {
		t.Fatal(err)
	}
	if len(body.Tools) != 1 || body.Parallel || body.Store || !body.Stream || body.Choice != "auto" || body.Model != spec.ModelRef || body.Limit != spec.OutputLimit {
		t.Fatal("unexpected request policy")
	}
	want, err := json.Marshal(spec.Messages)
	if err != nil || !bytes.Equal(body.Input, want) {
		t.Fatal("changed or added input", err, string(body.Input), string(want))
	}
	fn := body.Tools[0]
	if fn.Type != "function" || fn.Name != "TaskAction" || !fn.Strict || fn.Description != tool.Description || string(fn.Parameters) != tool.InputSchema {
		t.Fatal("changed function contract")
	}
	type schema struct {
		Type                 string
		Required             []string
		AdditionalProperties *bool
		Properties           map[string]schema
		Items                *schema
		AnyOf                []schema
		Enum                 []string
	}
	var root schema
	if err := json.Unmarshal(fn.Parameters, &root); err != nil {
		t.Fatal(err)
	}
	closed := func(obj schema) {
		t.Helper()
		if obj.Type != "object" || obj.AdditionalProperties == nil || *obj.AdditionalProperties || len(obj.Required) != len(obj.Properties) {
			t.Fatal("unsealed schema")
		}
		for k := range obj.Properties {
			if !slices.Contains(obj.Required, k) {
				t.Fatal("optional key in strict branch", k)
			}
		}
	}
	closed(root)
	items := root.Properties["actions"].Items
	if len(root.Properties) != 3 || root.Properties["task_description"].Type != "string" || root.Properties["reply"].Type != "string" || root.Properties["actions"].Type != "array" || items == nil {
		t.Fatal("expected exactly three typed fields")
	}
	// 检查适配器收到的每种动作形状，防止其他执行参数混入。
	shapes := map[string]bool{}
	for _, branch := range items.AnyOf {
		closed(branch)
		keys := slices.Clone(branch.Required)
		slices.Sort(keys)
		for _, op := range branch.Properties["op"].Enum {
			shapes[op+" "+strings.Join(keys, ",")] = true
		}
	}
	for _, shape := range []string{"start op", "start op,target_bot_id", "start mode,op,task_id", "start goal,input_refs,op", "start goal,input_refs,op,target_bot_id", "start goal,input_refs,mode,op,task_id", "stop op,task_id", "totop op,task_id", "totop op,result_of"} {
		if !shapes[shape] {
			t.Fatal("missing shape", shape)
		}
		delete(shapes, shape)
	}
	if len(shapes) != 0 {
		t.Fatal("unexpected actions", shapes)
	}
	for mode, want := range map[string]string{"publish_complete": "required", "publish_frames": "auto"} {
		spec.OutputMode = mode
		wire, err := encodeResponses(spec)
		var got responsesBody
		if err != nil || json.Unmarshal(wire, &got) != nil || got.Choice != want || got.Parallel || len(got.Tools) != 1 {
			t.Fatal("decision policy", mode)
		}
	}
	spec.ToolSpecs[0].Name = "SendMessage"
	spec.OutputMode = "publish_complete"
	wire, err = encodeResponses(spec)
	var send responsesBody
	if err != nil || json.Unmarshal(wire, &send) != nil || send.Choice != "required" {
		t.Fatal("complete chat must use its authorized message tool")
	}
	spec.ToolSpecs = append(spec.ToolSpecs, tool)
	if _, err := encodeResponses(spec); err == nil {
		t.Fatal("extra tool accepted")
	}
}
