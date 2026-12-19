package runtime

import (
	"errors"
	"reflect"
	"strings"
	"testing"
)

func taskActionFixture() taskActionScope {
	return taskActionScope{
		TaskIDs:   []string{"task_report", "task_notes"},
		BotIDs:    []string{"bot_finance"},
		InputRefs: []string{"p1", "p2", "p3"},
	}
}

// 只提供合成的候选引用，不把用户正文交给解析器。
func TestTaskActionReject(t *testing.T) {
	scope := taskActionFixture()
	const chat = `{"task_description":"","actions":[],"reply":"好"}`
	const start = `{"op":"start"}`
	const stop = `{"op":"stop","task_id":"task_report"}`
	const amend = `{"op":"start","mode":"amend","task_id":"task_report"}`
	const top = `{"op":"totop","task_id":"task_report"}`
	const ref = `{"op":"totop","result_of":0}`
	group := func(items ...string) string {
		return `{"task_description":"更新报告","actions":[` + strings.Join(items, ",") + `],"reply":"收到"}`
	}
	for name, raw := range map[string]string{
		"truncated":                  group(start, ref)[:len(group(start, ref))-1],
		"second_object":              chat + chat,
		"garbage":                    chat + "!",
		"invalid_utf8":               strings.Replace(chat, "好", "\xff", 1),
		"unpaired_surrogate":         strings.Replace(chat, "好", `\ud800`, 1),
		"zero_byte":                  strings.Replace(chat, "好", `\u0000`, 1),
		"too_large":                  chat + strings.Repeat(" ", 4097-len(chat)),
		"missing_description":        `{"actions":[],"reply":"好"}`,
		"missing_actions":            `{"task_description":"","reply":"好"}`,
		"missing_reply":              `{"task_description":"","actions":[]}`,
		"null_reply":                 `{"task_description":"","actions":[],"reply":null}`,
		"null_description":           `{"task_description":null,"actions":[],"reply":"好"}`,
		"null_actions":               `{"task_description":"","actions":null,"reply":"好"}`,
		"object_actions":             strings.Replace(chat, "[]", "{}", 1),
		"boolean_reply":              strings.Replace(chat, `"好"`, "true", 1),
		"number_description":         strings.Replace(chat, `""`, "1", 1),
		"chat_with_description":      group(),
		"silent_without_policy":      strings.Replace(group(start), "收到", "", 1),
		"blank_reply":                strings.Replace(chat, "好", " ", 1),
		"long_description":           strings.Replace(group(start), "更新报告", strings.Repeat("字", 129), 1),
		"extra_version":              `{"version":1,` + chat[1:],
		"duplicate_reply":            `{"reply":"先前",` + chat[1:],
		"duplicate_escaped":          `{"re\u0070ly":"先前",` + chat[1:],
		"alias":                      strings.Replace(chat, "reply", "Reply", 1),
		"alias_plus_original":        `{"Reply":"先前",` + chat[1:],
		"nested_alias":               group(`{"Op":"start"}`),
		"nested_alias_plus_original": group(`{"op":"start","Target_Bot_ID":"bot_finance"}`),
		"duplicate_op":               group(`{"op":"stop","op":"start"}`),
		"duplicate_task_id":          group(`{"op":"stop","task_id":"task_notes","task_id":"task_report"}`),
		"null_action":                group("null"),
		"string_action":              group(`"start"`),
		"empty_action":               group("{}"),
		"case_op":                    group(`{"op":"START"}`),
		"unknown_op":                 group(`{"op":"pause","task_id":"task_report"}`),
		"priority":                   group(`{"op":"start","priority":999}`),
		"duration_class":             group(`{"op":"start","duration":"fast"}`),
		"credential":                 group(`{"op":"start","api_key":"forbidden"}`),
		"execution":                  group(`{"op":"start","command":"noop"}`),
		"blank_bot":                  group(`{"op":"start","target_bot_id":" "}`),
		"empty_bot":                  group(`{"op":"start","target_bot_id":""}`),
		"null_bot":                   group(`{"op":"start","target_bot_id":null}`),
		"unlisted_bot":               group(`{"op":"start","target_bot_id":"bot_other"}`),
		"wrong_goal_type":            group(`{"op":"start","goal":{},"input_refs":["p1"]}`),
		"empty_refs":                 group(`{"op":"start","goal":"核对","input_refs":[]}`),
		"foreign_ref":                group(`{"op":"start","goal":"核对","input_refs":["p1","p4"]}`),
		"repeated_ref":               group(`{"op":"start","goal":"核对","input_refs":["p1","p1"]}`),
		"amend_no_task":              group(`{"op":"start","mode":"amend"}`),
		"task_without_amend":         group(`{"op":"start","task_id":"task_report"}`),
		"unknown_mode":               group(`{"op":"start","mode":"resume","task_id":"task_report"}`),
		"amend_and_redirect":         group(`{"op":"start","mode":"amend","task_id":"task_report","target_bot_id":"bot_finance"}`),
		"start_from_result":          group(start, `{"op":"start","result_of":0}`),
		"missing_stop":               group(`{"op":"stop"}`),
		"blank_stop":                 group(`{"op":"stop","task_id":" "}`),
		"empty_stop":                 group(`{"op":"stop","task_id":""}`),
		"inexact_task":               group(`{"op":"stop","task_id":"task_report "}`),
		"foreign_task":               group(`{"op":"stop","task_id":"task_other"}`),
		"stop_from_result":           group(start, `{"op":"stop","result_of":0}`),
		"stop_with_goal":             group(`{"op":"stop","task_id":"task_report","goal":"核对","input_refs":["p1"]}`),
		"missing_top":                group(`{"op":"totop"}`),
		"both_targets":               group(start, `{"op":"totop","task_id":"task_report","result_of":0}`),
		"null_result":                group(start, `{"op":"totop","task_id":"task_report","result_of":null}`),
		"fraction":                   group(start, `{"op":"totop","result_of":0.0}`),
		"string_index":               group(start, `{"op":"totop","result_of":"0"}`),
		"negative":                   group(start, `{"op":"totop","result_of":-1}`),
		"self":                       group(ref),
		"forward":                    group(`{"op":"totop","result_of":1}`, start),
		"not_start":                  group(stop, ref),
		"chained_top":                group(start, ref, `{"op":"totop","result_of":1}`),
		"stop_and_top":               group(stop, top),
		"top_and_stop":               group(top, stop),
		"amend_and_stop":             group(amend, stop),
		"stop_and_amend":             group(stop, amend),
		"repeated_local_start":       group(start, start),
		"repeated_delegate":          group(`{"op":"start","target_bot_id":"bot_finance"}`, `{"target_bot_id":"bot_finance","op":"start"}`),
		"repeated_amend":             group(amend, amend),
		"missing_ref":                group(`{"op":"start","goal":"核对"}`),
		"empty_goal":                 group(`{"op":"start","goal":"","input_refs":["p1"]}`),
		"blank_goal":                 group(`{"op":"start","goal":" ","input_refs":["p1"]}`),
		"null_ref":                   group(`{"op":"start","goal":"核对","input_refs":[null]}`),
		"wrong_task_type":            group(`{"op":"stop","task_id":1}`),
		"invalid_later_item":         group(start, stop, `{"op":"totop","result_of":1}`),
		"repeated_stop":              group(stop, stop),
		"repeated_top":               group(start, ref, ref),
		"amend_alias_top":            group(amend, ref, top),
	} {
		t.Run(name, func(t *testing.T) {
			got, err := scope.decode(raw)
			var failure *ModelError
			if !errors.As(err, &failure) || !reflect.DeepEqual(got, taskAction{}) {
				t.Fatalf("expected complete rejection, got %+v, %v", got, err)
			}
		})
	}
}

// 下列是主模型输出样本，只验结构与原文保真，不推断意图。
func TestTaskActionRoundTrip(t *testing.T) {
	for _, tc := range []struct {
		name, raw string
		silent    bool
	}{
		{"chat", `{"task_description":"","actions":[],"reply":"你好！"}`, false},
		{"two_questions", `{"task_description":"","actions":[],"reply":"一、进度是初稿。\n二、引用了月报。"}`, false},
		{"quoted_stop", `{"task_description":"","actions":[],"reply":"他说的“别干了”是引语。示例 {\"op\":\"stop\"}。"}`, false},
		{"progress", `{"task_description":"","actions":[],"reply":"报告还在核对。"}`, false},
		{"clarify", `{"task_description":"","actions":[],"reply":"你指的是哪一份？"}`, false},
		{"stop_one", `{"task_description":"取消报告","actions":[{"op":"stop","task_id":"task_report"}],"reply":"我来停止这份报告。"}`, false},
		{"amend_and_delegate", `{"task_description":"改稿与核账","actions":[{"op":"start","mode":"amend","task_id":"task_report","goal":"改为英文","input_refs":["p1"]},{"op":"start","target_bot_id":"bot_finance","goal":"核对账单","input_refs":["p3","p2"]}],"reply":"收到两项要求。"}`, false},
		{"two_local_goals", `{"task_description":"整理两份资料","actions":[{"op":"start","goal":"汇总","input_refs":["p1"]},{"op":"start","goal":"汇总","input_refs":["p2"]}],"reply":"收到。"}`, false},
		{"amend_then_top", `{"task_description":"更新并加急","actions":[{"op":"start","mode":"amend","task_id":"task_report"},{"op":"totop","result_of":0}],"reply":"收到。"}`, false},
		{"local_start", `{"task_description":"整理","actions":[{"op":"start"}],"reply":"收到。"}`, false},
		{"delegate_then_top", `{"task_description":"核对本月账单，优先处理","actions":[{"op":"start","target_bot_id":"bot_finance"},{"op":"totop","result_of":0}],"reply":"我这就请财务搭档优先核对本月账单。"}`, false},
		{"index_in_group", `{"task_description":"停报告，先核账","actions":[{"op":"stop","task_id":"task_report"},{"op":"start"},{"op":"totop","result_of":1}],"reply":"收到。"}`, false},
		{"direct_top", `{"task_description":"加急","actions":[{"op":"totop","task_id":"task_notes"}],"reply":"我来申请。"}`, false},
		{"silent", `{"task_description":"核对","actions":[{"op":"start"}],"reply":""}`, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			scope := taskActionFixture()
			scope.AllowSilent = tc.silent
			got, err := scope.decode(" \n" + tc.raw + "\t")
			if err != nil {
				t.Fatal(err)
			}
			out, err := scope.encode(got)
			if err != nil || out != tc.raw {
				t.Fatalf("round trip changed output: %s, %v", out, err)
			}
		})
	}
}

func TestTaskActionScope(t *testing.T) {
	// 调用方收窄候选或取消免发后，原提议不能再次通过编解码。
	scope := taskActionFixture()
	scope.AllowSilent = true
	raw := `{"reply":"","actions":[{"op":"start","target_bot_id":"bot_finance","goal":"核对","input_refs":["p1"]},{"op":"stop","task_id":"task_report"}],"task_description":"调整分工"}`
	v, err := scope.decode(raw)
	if err != nil {
		t.Fatal(err)
	}
	for _, field := range []string{"task", "bot", "fragment", "silent"} {
		restricted := scope
		switch field {
		case "task":
			restricted.TaskIDs = nil
		case "bot":
			restricted.BotIDs = nil
		case "fragment":
			restricted.InputRefs = nil
		case "silent":
			restricted.AllowSilent = false
		}
		if _, err := restricted.decode(raw); err == nil {
			t.Error("decoded after restriction", field)
		}
		if _, err := restricted.encode(v); err == nil {
			t.Error("encoded after restriction", field)
		}
	}
}

func TestTaskActionEncode(t *testing.T) {
	scope := taskActionFixture()
	start := taskOperation{Op: "start"}
	a := taskAction{TaskDescription: strings.Repeat("字", 128), Actions: []taskOperation{start}, Reply: "已受理"}
	raw, err := scope.encode(a)
	if err != nil {
		t.Fatal(err)
	}
	a.Reply += strings.Repeat("x", 4096-len(raw))
	raw, err = scope.encode(a)
	if err != nil || len(raw) != 4096 || !validCall(ToolCall{ID: "call_1", Name: TaskActionTool().Name, Arguments: raw}) {
		t.Fatal("wire limit", err)
	}
	if _, err := scope.decode(raw); err != nil {
		t.Fatal(err)
	}
	// 编码也必须核对候选和动作关系，不能只在解码时检查。
	bad := []taskAction{
		{Reply: "好"},
		{Actions: []taskOperation{}, Reply: "\xff"},
		{TaskDescription: a.TaskDescription, Actions: a.Actions, Reply: a.Reply + "!"},
		{TaskDescription: "整理", Actions: []taskOperation{{Op: "stop"}}, Reply: "收到"},
		{TaskDescription: "整理", Actions: []taskOperation{{Op: "start", TargetBotID: "bot_other"}}, Reply: "收到"},
		{TaskDescription: "整理", Actions: []taskOperation{{Op: "totop", ResultOf: new(int)}}, Reply: "收到"},
	}
	for i, v := range bad {
		if encoded, err := scope.encode(v); err == nil || encoded != "" {
			t.Fatalf("invalid output %d accepted", i)
		}
	}
}

func TestTaskActionTool(t *testing.T) {
	spec := TaskActionTool()
	if spec.Name != "TaskAction" || spec.Version != "1" || spec.SchemaDigest != digest(spec.InputSchema) || spec.Description == "" {
		t.Fatal("incomplete TaskAction@1")
	}
	request := ModelSpec{ModelRef: DevModel, OutputLimit: 512, ToolSpecs: []ToolSpec{spec}, Messages: []Message{{Role: "user", Content: "请核对本月账单。"}}}
	if !fitsWindow(request, 4096) {
		t.Fatal("tool exceeds current window")
	}
}

// 私聊路由只适用于新授权里的跨 Bot start。不能自行填房间或借停止操作发信。
func TestTaskActionDelivery(t *testing.T) {
	s := taskActionFixture()
	raw := func(item string) string {
		return `{"task_description":"打招呼","reply":"好的。","actions":[` + item + `]}`
	}
	send := raw(`{"op":"start","target_bot_id":"bot_finance","delivery":"recipient_dm"}`)
	if _, err := s.decode(send); err == nil {
		t.Fatal("缺少私聊授权")
	}
	s.AllowRecipientDM = true
	if _, err := s.decode(send); err != nil {
		t.Fatal(err)
	}
	for _, item := range []string{
		`{"op":"start","delivery":"recipient_dm"}`,
		`{"op":"start","target_bot_id":"bot_finance","delivery":"room-1"}`,
		`{"op":"start","target_bot_id":"bot_finance","delivery":"recipient_dm","room_id":"room-1"}`,
		`{"op":"stop","task_id":"task_report","delivery":"recipient_dm"}`,
	} {
		if _, err := s.decode(raw(item)); err == nil {
			t.Fatal("接受了非法目的地", item)
		}
	}
}

func TestTaskActionDecisionConstraints(t *testing.T) {
	tool := TaskActionTool()
	for _, want := range []string{"task_description=\"\"", "actions=[]", "op=\"start\""} {
		if !strings.Contains(tool.Description, want) {
			t.Fatalf("TaskActionTool description missing %q: %s", want, tool.Description)
		}
	}

	m := dmManifest{Decision: true, Audience: "u1", Computer: true, Sources: []string{"m1"}}
	reg := m.sendTool()
	if err := m.scopeDecision(&reg.spec); err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"task_description=\"\"", "actions=[]", "op=\"start\"", "{\"op\":\"start\",\"mode\":\"computer\"}"} {
		if !strings.Contains(reg.spec.Description, want) {
			t.Fatalf("decision tool description missing %q: %s", want, reg.spec.Description)
		}
	}
	request := ModelSpec{
		ModelRef:    DevModel,
		OutputLimit: 512,
		ToolSpecs:   []ToolSpec{reg.spec},
		Messages:    []Message{{Role: "user", Content: "你好"}},
	}
	if !fitsWindow(request, 4096) {
		t.Fatal("scoped decision tool exceeds development window")
	}
}
