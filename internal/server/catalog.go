package server

import (
	"encoding/json"
	"net/http"
	"regexp"
)

// 客户只选销售地区，不提供付款主体、价格、权益、模型或计量字段。
var planMarket = regexp.MustCompile(`^region=([A-Z]{2})$`)

func (c *customers) pricing(w http.ResponseWriter, r *http.Request, token []byte) {
	var market, device any
	var in struct {
		Version     int
		Device      string `json:"device_id"`
		Epoch       int64  `json:"control_epoch"`
		Scope       string
		Consent     bool
		Task        string `json:"task_id"`
		Revision    int64  `json:"task_revision"`
		Surface     string
		Audio       *bool
		Instruction string
		Speed       string
	}
	switch r.URL.Path {
	case "/api/catalog/plans":
		match := planMarket.FindStringSubmatch(r.URL.RawQuery)
		if len(match) != 2 {
			reject(w, 422, "invalid_market")
			return
		}
		market = match[1]
	case "/api/skydive/sessions":
		if !decode(w, r, &in, "version", "device_id", "control_epoch", "scope", "consent", "task_id?", "task_revision?", "surface?", "audio?", "instruction?", "speed?") {
			return
		}
		if in.Version != 1 || !uuid.MatchString(in.Device) || in.Epoch < 1 || in.Scope != "view" && in.Scope != "control" {
			reject(w, 422, "invalid_device_request")
			return
		}
		if in.Instruction != "" {
			reject(w, 422, "computer_requires_dm")
			return
		}
		if in.Speed != "" {
			if !in.Consent || in.Surface != "X11:18" || in.Scope != "control" || in.Audio == nil || *in.Audio || in.Task != "" || in.Revision != 0 || (in.Speed != "balanced" && in.Speed != "demo" && in.Speed != "fast") {
				reject(w, 403, "consent_required")
				return
			}
			c.skyReply(w, r, token, "arm", map[string]any{"device_id": in.Device, "control_epoch": in.Epoch, "scope": "control", "surface": in.Surface, "audio": false, "speed": in.Speed, "consent": true})
			return
		}
		if in.Task != "" || in.Surface != "" || in.Audio != nil || in.Scope == "control" {
			if !uuid.MatchString(in.Task) || in.Revision <= 0 || in.Audio == nil || !*in.Audio && !in.Consent || *in.Audio || in.Surface != "X11:18" {
				reject(w, 403, "consent_required")
				return
			}
			p := map[string]any{"device_id": in.Device, "surface": in.Surface, "scope": in.Scope, "audio": false, "consent": true, "control_epoch": in.Epoch, "task_id": in.Task, "task_revision": in.Revision}
			c.skyReply(w, r, token, "start", p)
			return
		}
		device = in.Device
	}
	if market == nil && r.URL.RawQuery != "" {
		reject(w, 422, "invalid_parameter")
		return
	}
	var data json.RawMessage
	if err := c.db.QueryRow(r.Context(), "select app.customer_pricing($1,$2,$3,$4,$5)", token, market, device, in.Epoch, in.Consent).Scan(&data); err != nil {
		failure(w, err)
		return
	}
	if device == nil {
		if r.URL.Path == "/api/billing/entitlements" && c.batchEnabled() {
			var fields map[string]json.RawMessage
			var sky map[string]json.RawMessage
			if json.Unmarshal(data, &fields) == nil && json.Unmarshal(fields["skydive"], &sky) == nil && sky != nil && string(sky["batch_plan"]) == "true" {
				sky["keyframe"] = json.RawMessage("true")
				if fastEnabled() {
					sky["fast"] = json.RawMessage("true")
				}
				fields["skydive"], _ = json.Marshal(sky)
				reply(w, 200, fields)
				return
			}
		}
		reply(w, 200, data)
		return
	}
	// 只接权益预检。客户端勾选不构成同意凭证，未接专用路由时不创建会话或下发许可。
	var state struct{ Skydive struct{ Reason string } }
	if json.Unmarshal(data, &state) != nil {
		reject(w, 503, "skydive_unavailable")
		return
	}
	switch state.Skydive.Reason {
	case "skydive_not_entitled":
		reject(w, 403, "skydive_not_entitled")
	case "skydive_budget_exhausted":
		reject(w, 409, "skydive_budget_exhausted")
	default:
		reject(w, 503, "skydive_unavailable")
	}
}

// 只提交原消息引用，当前权限、暂存回执与工作额度在同一事务复核。
func (c *customers) changeChoice(w http.ResponseWriter, r *http.Request, token []byte, task string) {
	var in struct {
		Version  int
		Source   string `json:"source_id"`
		Action   string
		Expected int64 `json:"expected_revision"`
	}
	if !decode(w, r, &in, "version", "source_id", "action", "expected_revision") {
		return
	}
	if in.Version != 1 || !uuid.MatchString(in.Source) || in.Expected != 1 || (in.Action != "withdraw" && in.Action != "apply") {
		reject(w, 422, "invalid_change")
		return
	}
	var data json.RawMessage
	err := c.control.QueryRow(r.Context(), "select app.change_choice($1,$2,$3,$4,$5,$6)", token, task, in.Source, r.Header.Get("Idempotency-Key"), in.Action, in.Expected).Scan(&data)
	if err != nil {
		failure(w, err)
		return
	}
	reply(w, 200, data)
}
