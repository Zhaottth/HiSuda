package runtime

import (
	"strings"
	"testing"
	"unicode"
)

// 只检验内部指令，用户输入、群名和交付原文不参与翻译。
func TestEnglishModelInstructions(t *testing.T) {
	english := func(text string) {
		t.Helper()
		if text == "" || strings.IndexFunc(text, func(r rune) bool { return unicode.Is(unicode.Han, r) }) >= 0 {
			t.Error("expected English instruction", text)
		}
	}
	m := dmManifest{Sources: []string{"u"}, TurnText: `{"group_options":{"a":"小舟"},"group_self":"a","group_targets":{"g":"新群"}}`}
	english(m.sendTool().spec.Description)
	m.Source.Group = true
	english(m.sendTool().spec.Description)
	m.Decision = true
	english(m.sendTool().spec.Description)
	english(TaskActionTool().Description)
	for _, child := range []childInput{{summary: "已验原文"}, {source: "u", text: "保留原文", outputLimit: 1536, assignment: "分工", part: 1}, {source: "u", text: "保留原文", evidence: "证据"}} {
		var spec ModelSpec
		if err := child.project(&spec, []Entry{{InputID: "u"}, {}}); err != nil {
			t.Fatal(err)
		}
		english(spec.Messages[0].Content)
		if !strings.Contains(spec.Messages[1].Content, "原文") {
			t.Fatal("user material changed")
		}
	}
}

func TestGroupMemberTool(t *testing.T) {
	m := dmManifest{Sources: []string{"msg"}, TurnText: `{"member_options":{"add:b":"小舟","remove:c":"小满"}}`}
	m.Source.Group = true
	if !strings.Contains(m.sendTool().spec.InputSchema, "member_change") {
		t.Fatal("missing member action")
	}
	const good = `{"body":"OK","reaction":null,"continue_discussion":false,"member_change":"add:b"}`
	if text, only, ok := m.reactionArguments(good); !ok || only || text != `{"body":"OK"}` {
		t.Fatal("lost member change")
	}
	for _, bad := range []string{strings.Replace(good, "add:b", "remove:b", 1), strings.Replace(good, "add:b", "archive", 1), strings.Replace(good, "null", `"👍"`, 1), strings.Replace(good, "false", "true", 1)} {
		if _, _, ok := m.reactionArguments(bad); ok {
			t.Fatal("mixed or unscoped change")
		}
	}
	m.Source.Group = false
	if strings.Contains(m.sendTool().spec.InputSchema, "member_change") {
		t.Fatal("DM member action")
	}
}

func TestGroupMemberTurnGuidance(t *testing.T) {
	for _, decision := range []bool{false, true} {
		m := dmManifest{Sources: []string{"u"}, Decision: decision}
		m.Source.Group = true
		for _, input := range []string{`{}`, `{"member_options":{"add:b":"阿澄"}}`} {
			m.TurnText = input
			spec := m.sendTool().spec
			want := "Pass"
			if input != "{}" {
				want = "member_change"
			}
			if !strings.Contains(spec.InputSchema, `"description":"`) || !strings.Contains(spec.InputSchema, want) ||
				spec.SchemaDigest != digest(spec.InputSchema) || strings.IndexFunc(spec.InputSchema, func(r rune) bool { return unicode.Is(unicode.Han, r) }) >= 0 {
				t.Errorf("missing English group guidance for %s (%s)", spec.Name, want)
			}
		}
	}
}

func TestGroupMemberFollowup(t *testing.T) {
	m := dmManifest{Sources: []string{"msg"}, TurnText: `{"member_options":{"remove:c":"阿澄"},"member_reference":{"via":"added","name":"阿澄"}}`}
	m.Source.Group = true
	spec := m.sendTool().spec
	if !strings.Contains(spec.InputSchema, "clarify") || !strings.Contains(spec.Description, "member_reference") || strings.IndexFunc(spec.Description, func(r rune) bool { return unicode.Is(unicode.Han, r) }) >= 0 {
		t.Fatal("missing contextual member tool")
	}
	const ask = `{"body":"你指阿澄吗？","reaction":null,"member_change":"clarify","continue_discussion":false}`
	if _, only, ok := m.reactionArguments(ask); !ok || only {
		t.Fatal("missing clarification")
	}
	for _, invalid := range []string{
		strings.Replace(ask, "false", "true", 1), strings.Replace(ask, "null", `"👍"`, 1),
		strings.Replace(ask, "clarify", "remove:x", 1), strings.Replace(ask, "clarify", "add:c", 1),
	} {
		if _, _, ok := m.reactionArguments(invalid); ok {
			t.Fatal("unscoped choice")
		}
	}
	m.Source.Group = false
	if _, _, ok := m.reactionArguments(ask); ok {
		t.Fatal("group confirmation in DM")
	}
}

func TestDirectMemberTool(t *testing.T) {
	m := dmManifest{Sources: []string{"msg"}, TurnText: `{"group_self":"a","group_options":{"a":"阿澄","b":"小舟"},"group_targets":{"g":"项目讨论"},"member_group":{"id":"g","title":"项目讨论","revision":4},"member_options":{"add:b":"小舟"}}`}
	tool := m.sendTool().spec
	if !strings.Contains(tool.InputSchema, "member_change") || !strings.Contains(tool.InputSchema, "add:b") || strings.Contains(tool.InputSchema, "continue_discussion") {
		t.Fatal("missing scoped private member action")
	}
	const good = `{"body":"OK","create_group":null,"post_group":null,"reaction":null,"member_change":"add:b"}`
	validate := func(arg string) bool {
		raw, ok := m.groupArguments(arg)
		if !ok {
			return false
		}
		got, only, ok := m.reactionArguments(raw)
		return ok && !only && got == `{"body":"OK"}`
	}
	if !validate(good) {
		t.Fatal("private member action lost")
	}
	for _, bad := range []string{
		strings.Replace(good, "add:b", "remove:b", 1),
		strings.Replace(good, "add:b", "add:x", 1),
		strings.Replace(good, `"post_group":null`, `"post_group":"g"`, 1),
		strings.Replace(good, `"create_group":null`, `"create_group":{"title":"test","bots":["b"]}`, 1),
		strings.Replace(good, `"reaction":null`, `"reaction":"👍"`, 1),
	} {
		if validate(bad) {
			t.Fatal("unsafe member change")
		}
	}
	for _, replacement := range [][2]string{
		{`"id":"g"`, `"id":""`},
		{`"revision":4`, `"revision":0`},
		{`"add:b"`, `"add:a"`},
		{`"add:b"`, `"add:x"`},
		{`"add:b"`, `"archive:b"`},
		{`"add:b"`, `"add:b":"小舟","remove:b"`},
	} {
		bad := m
		bad.TurnText = strings.Replace(m.TurnText, replacement[0], replacement[1], 1)
		if strings.Contains(bad.sendTool().spec.InputSchema, "member_change") {
			t.Fatal("invalid private member projection", replacement[1])
		}
	}
	m.Sources = append(m.Sources, "other")
	if strings.Contains(m.sendTool().spec.InputSchema, "member_change") {
		t.Fatal("multi-source change")
	}
}

func TestDirectGroupPost(t *testing.T) {
	m := dmManifest{Sources: []string{"u"}, TurnText: `{"group_options":{"a":"阿澄"},"group_self":"a","group_targets":{"g":"出游群"}}`}
	if !strings.Contains(m.sendTool().spec.InputSchema, "post_group") {
		t.Fatal("post capability missing")
	}
	const okCall = `{"body":"你好","post_group":"g","create_group":null}`
	if raw, ok := m.groupArguments(okCall); !ok || raw != `{"body":"你好"}` {
		t.Fatal("valid group post")
	}
	for _, raw := range []string{
		`{"body":"你好","post_group":"other"}`,
		`{"body":"你好","post_group":"g","create_group":{"title":"群","bots":["a"]}}`,
		`{"body":"","post_group":"g","reaction":"👍"}`,
		`{"body":"你好","post_group":"g","post_group":"g"}`,
	} {
		if _, ok := m.groupArguments(raw); ok {
			t.Fatal("unsafe group post")
		}
	}
	m.Source.Group = true
	if strings.Contains(m.sendTool().spec.InputSchema, "post_group") {
		t.Fatal("group forwarding")
	}
}

func TestGroupRequestBoundary(t *testing.T) {
	m := dmManifest{Sources: []string{"u"}, TurnText: `{"group_options":{"b":"小舟","a":"阿澄"},"group_self":"a"}`}
	tool := m.sendTool().spec
	if !strings.Contains(tool.InputSchema, `"enum":["a","b"]`) || tool.SchemaDigest != digest(tool.InputSchema) {
		t.Fatal("unstable or unscoped group request")
	}
	const proposal = `"create_group":{"title":"周末","bots":["b","a"]}`
	const valid = `{"body":"好",` + proposal + `}`
	for _, raw := range []string{
		strings.Replace(valid, `"b"`, `"unknown"`, 1),
		strings.Replace(valid, `"b"`, `"a"`, 1),
		strings.Replace(valid, `"周末"`, `" "`, 1),
		strings.Replace(valid, `"bots"`, `"users":[],"bots"`, 1),
		`{"body":"好","create_group":null,` + proposal + `}`,
	} {
		if _, ok := m.groupArguments(raw); ok {
			t.Fatalf("invalid proposal accepted %s", raw)
		}
	}
	if got, ok := m.groupArguments(valid); !ok || got != `{"body":"好"}` {
		t.Fatal("valid request lost")
	}
	m.Decision = true
	if _, ok := m.groupArguments(`{"task_description":"","actions":[{"op":"start"}],"reply":"好",` + proposal + `}`); ok {
		t.Fatal("mixed execution")
	}
	if _, ok := m.groupArguments(`{"task_description":"","actions":[ ],"reply":"好",` + proposal + `}`); !ok {
		t.Fatal("valid empty actions rejected")
	}
	m.Decision = false
	for _, change := range []func(*dmManifest){
		func(d *dmManifest) { d.TurnText = `{"inputs":[{"text":"group_options"}]}` },
		func(d *dmManifest) { d.Source.Group = true },
		func(d *dmManifest) { d.Sources = []string{"u", "v"} },
		func(d *dmManifest) { d.Work = true },
		func(d *dmManifest) { d.FileShare = "file" },
		func(d *dmManifest) { d.Target = "task" },
	} {
		d := m
		change(&d)
		if strings.Contains(d.sendTool().spec.InputSchema, "create_group") {
			t.Fatal("unexpected group capability")
		}
	}
}
