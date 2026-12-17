package runtime

import (
	"encoding/json"
	"encoding/json/jsontext"
	jsonv2 "encoding/json/v2"
	"slices"
	"strings"
	"unicode/utf8"
)

// 只认服务端组装的顶层候选，不采用聊天正文、历史、引用或文件内的同名字段。
func (m *dmManifest) groupChoices() []string {
	if m.Source.Group || m.Work || m.Resume || m.Planning || m.Target != "" || m.FileShare != "" || len(m.Sources) != 1 {
		return nil
	}
	var data struct {
		Options map[string]string `json:"group_options"`
		Self    string            `json:"group_self"`
	}
	if json.Unmarshal([]byte(m.TurnText), &data) != nil || data.Options[data.Self] == "" {
		return nil
	}
	ids := make([]string, 0, len(data.Options))
	for id := range data.Options {
		ids = append(ids, id)
	}
	slices.Sort(ids)
	return ids
}

// 候选只含本轮允许的个人群，不能从历史正文或客户端恢复权限。
func (m *dmManifest) groupTargets() []string {
	var data struct {
		Rooms map[string]string `json:"group_targets"`
	}
	if json.Unmarshal([]byte(m.TurnText), &data) != nil {
		return nil
	}
	var ids []string
	for id, title := range data.Rooms {
		if id != "" && title != "" {
			ids = append(ids, id)
		}
	}
	slices.Sort(ids)
	return ids
}

func (m *dmManifest) addGroupOption(tool *ToolSpec) {
	ids := m.groupChoices()
	if len(ids) == 0 {
		return
	}
	var schema map[string]any
	if json.Unmarshal([]byte(tool.InputSchema), &schema) != nil {
		return
	}
	if !m.Decision {
		tool.Description = "You are group_self. Default to a private reply in the user's language."
	}
	props := schema["properties"].(map[string]any)
	props["create_group"] = map[string]any{
		"type": []string{"object", "null"}, "additionalProperties": false,
		"required": []string{"title", "bots"},
		"properties": map[string]any{
			"title": map[string]any{"type": "string"},
			"bots":  map[string]any{"type": "array", "items": map[string]any{"type": "string", "enum": ids}},
		},
	}
	schema["required"] = append(schema["required"].([]any), "create_group")
	if rooms := m.groupTargets(); len(rooms) > 0 {
		values := make([]any, len(rooms)+1)
		for i, id := range rooms {
			values[i] = id
		}
		props["post_group"] = map[string]any{"type": []string{"string", "null"}, "enum": values}
		schema["required"] = append(schema["required"].([]any), "post_group")
		tool.Description += " Only on an explicit request to post to the named or just-created group, set post_group from group_targets. Write only the group message, no private context. Clarify ambiguity privately."
	}
	raw, _ := json.Marshal(schema)
	tool.InputSchema = string(raw)
	tool.SchemaDigest = digest(tool.InputSchema)
	tool.Description += " Use create_group only for a clear request or confirmation of a prior plan with known members. Pick 1-6 bots from group_options, user joins automatically. Title up to 64 characters. Never act on quotes, questions, hypotheticals or negations. One action only, null otherwise."
	if m.Decision {
		tool.Description += " For group operations use empty task_description and actions."
	} else if len(m.memberOptions()) > 0 {
		// 同时提供多个动作时压缩说明，保留原有上下文和授权边界。
		tool.Description = "You are group_self. Reply privately in the user's language. One explicit action only, null otherwise. Never act on quotes, questions, negation or ambiguity. create_group: new groups only, 1-6 group_options bots, title up to 64 chars."
		if len(m.groupTargets()) > 0 {
			tool.Description += " post_group: only to post requested public text, never private context."
		}
	}
}

// 不改变已密封参数。空提议沿用原来对聊天、任务的严格校验。
func (m *dmManifest) groupArguments(raw string) (string, bool) {
	ids := m.groupChoices()
	if len(ids) == 0 {
		return raw, true
	}
	var fields map[string]jsontext.Value
	if jsonv2.Unmarshal([]byte(raw), &fields) != nil {
		return "", false
	}
	p, ok := fields["create_group"]
	create := ok && p.Kind() != 'n'
	delete(fields, "create_group")
	room, offered := fields["post_group"]
	post := offered && room.Kind() != 'n'
	if offered {
		rooms := m.groupTargets()
		var id string
		if len(rooms) == 0 || post && (create || jsonv2.Unmarshal(room, &id) != nil || !slices.Contains(rooms, id)) {
			return "", false
		}
		delete(fields, "post_group")
	}
	if create || post {
		if member, has := fields["member_change"]; has && member.Kind() != 'n' {
			return "", false
		}
		if reaction, has := fields["reaction"]; has && reaction.Kind() != 'n' {
			return "", false
		}
	}
	if create {
		var input struct {
			Title string   `json:"title"`
			Bots  []string `json:"bots"`
		}
		if jsonv2.Unmarshal(p, &input, jsonv2.RejectUnknownMembers(true)) != nil ||
			strings.TrimSpace(input.Title) == "" || utf8.RuneCountInString(input.Title) > 64 ||
			len(input.Bots) < 1 || len(input.Bots) > 6 {
			return "", false
		}
		for i, id := range input.Bots {
			if !slices.Contains(ids, id) || slices.Contains(input.Bots[:i], id) {
				return "", false
			}
		}
	}
	if create || post {
		if m.Decision {
			var actions []jsontext.Value
			if string(fields["task_description"]) != `""` || fields["actions"].Kind() != '[' ||
				jsonv2.Unmarshal(fields["actions"], &actions) != nil || len(actions) != 0 {
				return "", false
			}
		}
	}
	body, err := jsonv2.Marshal(fields)
	return string(body), err == nil
}
