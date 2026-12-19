package runtime

import (
	"encoding/json"
	"encoding/json/jsontext"
	jsonv2 "encoding/json/v2"
	"fmt"
	"io"
	"slices"
	"strings"
	"unicode/utf8"
)

// TaskAction@1 只描述主模型本轮提议。候选和免发依据由调用方提供，不能随参数自报。
type taskActionScope struct {
	TaskIDs, BotIDs, InputRefs []string
	Computer                   bool
	AllowSilent                bool
	AllowRecipientDM           bool
}

type taskAction struct {
	TaskDescription string          `json:"task_description"`
	Actions         []taskOperation `json:"actions"`
	Reply           string          `json:"reply"`
}

type taskOperation struct {
	Op          string   `json:"op"`
	Mode        string   `json:"mode,omitempty"`
	TaskID      string   `json:"task_id,omitempty"`
	TargetBotID string   `json:"target_bot_id,omitempty"`
	Delivery    string   `json:"delivery,omitempty"`
	Goal        string   `json:"goal,omitempty"`
	InputRefs   []string `json:"input_refs,omitzero"`
	ResultOf    *int     `json:"result_of,omitzero"` // 0 指向首项，nil 才表示未引用。
}

// 与 validCall 和 Responses 普通工具的累计参数上限相同，不使用计划工具的例外。
const taskActionBytes = 4096

// 简述和分目标沿用计划标题的字符上限。
const taskTitleLimit = 128

func (s taskActionScope) decode(raw string) (taskAction, error) {
	bad := &ModelError{"invalid_task_action_json"}
	if len(raw) > taskActionBytes || !utf8.ValidString(raw) {
		return taskAction{}, bad
	}
	d := json.NewDecoder(strings.NewReader(raw))
	if !uniquePlanJSON(d, 0) {
		return taskAction{}, bad
	}
	if _, err := d.Token(); err != io.EOF {
		return taskAction{}, bad
	}

	// 精确取键，区分缺失、null、空串和空数组。标准库 v2 同时拒绝孤立代理项。
	var fields map[string]jsontext.Value
	var items []map[string]jsontext.Value
	var out taskAction
	if jsonv2.Unmarshal([]byte(raw), &fields) != nil || len(fields) != 3 ||
		fields["task_description"].Kind() != '"' || fields["reply"].Kind() != '"' || fields["actions"].Kind() != '[' ||
		jsonv2.Unmarshal(fields["task_description"], &out.TaskDescription) != nil ||
		jsonv2.Unmarshal(fields["reply"], &out.Reply) != nil ||
		jsonv2.Unmarshal(fields["actions"], &items) != nil {
		return taskAction{}, bad
	}
	out.Actions = make([]taskOperation, len(items))
	for i, item := range items {
		a := &out.Actions[i]
		for k, v := range item {
			var dst any
			switch k {
			case "op":
				dst = &a.Op
			case "mode":
				dst = &a.Mode
			case "task_id":
				dst = &a.TaskID
			case "delivery":
				dst = &a.Delivery
			case "target_bot_id":
				dst = &a.TargetBotID
			case "goal":
				dst = &a.Goal
			case "input_refs":
				dst = &a.InputRefs
			case "result_of":
				dst = &a.ResultOf
			default:
				return taskAction{}, bad
			}
			if v.Kind() == 'n' || string(v) == `""` || jsonv2.Unmarshal(v, dst) != nil {
				return taskAction{}, bad
			}
		}
	}
	if err := s.validate(out); err != nil {
		return taskAction{}, err
	}
	return out, nil
}

func (s taskActionScope) encode(out taskAction) (string, error) {
	if err := s.validate(out); err != nil {
		return "", err
	}
	raw, err := jsonv2.Marshal(out)
	if err != nil || len(raw) > taskActionBytes {
		return "", &ModelError{"invalid_task_action_json"}
	}
	return string(raw), nil
}

func taskActionShort(text string) bool {
	return strings.TrimSpace(text) != "" && !strings.ContainsRune(text, 0) && utf8.RuneCountInString(text) <= taskTitleLimit
}

func taskActionCandidate(ids []string, id string) bool {
	return id != "" && strings.TrimSpace(id) == id && !strings.ContainsRune(id, 0) && slices.Contains(ids, id)
}

func (s taskActionScope) validStart(a taskOperation, prior []taskOperation) bool {
	if a.ResultOf != nil {
		return false
	}
	switch a.Mode {
	case "computer":
		return s.Computer && len(prior) == 0 && a.TaskID == "" && a.Goal == "" && a.InputRefs == nil && a.TargetBotID == ""
	case "amend":
		if a.TaskID == "" || a.TargetBotID != "" {
			return false
		}
	case "":
		if a.TaskID != "" || a.TargetBotID != "" && !taskActionCandidate(s.BotIDs, a.TargetBotID) {
			return false
		}
		// 同一接收方可有多个独立目标，只拒绝本组中完全相同的新建提议。
		for _, p := range prior {
			if p.Op == "start" && p.Mode == "" && p.TargetBotID == a.TargetBotID && p.Goal == a.Goal && slices.Equal(p.InputRefs, a.InputRefs) {
				return false
			}
		}
	default:
		return false
	}
	if a.Goal == "" && a.InputRefs == nil {
		return true
	}
	if !taskActionShort(a.Goal) || len(a.InputRefs) == 0 {
		return false
	}
	for j, ref := range a.InputRefs {
		if !taskActionCandidate(s.InputRefs, ref) || slices.Contains(a.InputRefs[:j], ref) {
			return false
		}
	}
	return true
}

func (s taskActionScope) validate(out taskAction) error {
	if out.Actions == nil || out.TaskDescription != "" && (len(out.Actions) == 0 || !taskActionShort(out.TaskDescription)) {
		return &ModelError{"invalid_task_action_content"}
	}
	if strings.ContainsRune(out.Reply, 0) || strings.TrimSpace(out.Reply) == "" && (out.Reply != "" || !s.AllowSilent) {
		return &ModelError{"invalid_task_action_reply"}
	}
	// 同一任务可同时改稿和加急。停止与两者互斥，引用改稿结果时按原任务合并检查。
	seen := map[string]map[string]bool{}
	raised := map[int]bool{}
	bad := &ModelError{"invalid_task_action_target"}
	for i, a := range out.Actions {
		id := a.TaskID
		// 交付目的地只在新授权的一跳委派中可选，房间由服务端确定。
		if a.Delivery != "" && (a.Op != "start" || a.TargetBotID == "" || !s.AllowRecipientDM || (a.Delivery != "origin" && a.Delivery != "recipient_dm")) {
			return bad
		}
		if id != "" && !taskActionCandidate(s.TaskIDs, id) {
			return bad
		}
		if a.Op != "start" && (a.Mode != "" || a.TargetBotID != "" || a.Goal != "" || a.InputRefs != nil) {
			return bad
		}
		switch a.Op {
		case "start":
			if a.Mode == "computer" && len(out.Actions) != 1 || !s.validStart(a, out.Actions[:i]) {
				return bad
			}
		case "stop":
			if id == "" || a.ResultOf != nil {
				return bad
			}
		case "totop":
			if a.ResultOf == nil {
				if id == "" {
					return bad
				}
			} else {
				j := *a.ResultOf
				if id != "" || j < 0 || j >= i || out.Actions[j].Op != "start" || raised[j] {
					return bad
				}
				raised[j] = true
				id = out.Actions[j].TaskID
			}
		default:
			return &ModelError{"invalid_task_action_op"}
		}
		if id == "" {
			continue
		}
		ops := seen[id]
		if ops == nil {
			ops = map[string]bool{}
			seen[id] = ops
		} else if ops[a.Op] || ops["stop"] || a.Op == "stop" {
			return &ModelError{"conflicting_task_actions"}
		}
		ops[a.Op] = true
	}
	return nil
}

// TaskActionTool 只返回私有协议说明，不注册执行器。版本独立于供应商工具名。
func TaskActionTool() ToolSpec {
	// 严格模式下每个对象的所有键均必填。用封闭分支表示省略，避免 null 被解释为目标。
	const start = `"op":{"type":"string","enum":["start"]}`
	const task = `"task_id":{"type":"string"}`
	const bot = `"target_bot_id":{"type":"string"}`
	const amend = `"mode":{"type":"string","enum":["amend"]},` + task
	short := fmt.Sprintf(`{"type":"string","maxLength":%d}`, taskTitleLimit)
	detail := `,"goal":` + short + `,"input_refs":{"type":"array","minItems":1,"items":{"type":"string"}}`
	var variants []string
	add := func(properties, required string) {
		variants = append(variants, `{"type":"object","properties":{`+properties+`},"required":[`+required+`],"additionalProperties":false}`)
	}
	addStart := func(properties, required string) {
		add(properties, required)
		add(properties+detail, required+`,"goal","input_refs"`)
	}
	addStart(start, `"op"`)
	addStart(start+","+bot, `"op","target_bot_id"`)
	addStart(start+","+amend, `"op","mode","task_id"`)
	add(`"op":{"type":"string","enum":["stop","totop"]},`+task, `"op","task_id"`)
	add(`"op":{"type":"string","enum":["totop"]},"result_of":{"type":"integer","minimum":0}`, `"op","result_of"`)
	schema := `{"type":"object","properties":{"task_description":` + short + `,"actions":{"type":"array","items":{"anyOf":[` + strings.Join(variants, ",") + `]}},"reply":{"type":"string"}},"required":["task_description","actions","reply"],"additionalProperties":false}`
	return ToolSpec{Name: "TaskAction", Version: "1", InputSchema: schema, SchemaDigest: digest(schema),
		Description: "Reply directly. Keep task_description=\"\" and actions=[] for chat, greetings, follow-ups, explanations, writing/code Q&A, quotes, questions, negation, or ambiguity. Output op=\"start\" only on explicit external tool, background, delegation, or computer request. Authorized targets only. result_of is 0-based.",
		Scope:       "chat", Executor: "product", SideEffectClass: "control"}
}
