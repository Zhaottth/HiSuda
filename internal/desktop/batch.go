// Package desktop 定义运行时和设备共同使用的低风险输入协议。
package desktop

import (
	"encoding/json/v2"
	"errors"
	"strings"
	"unicode"
)

type Control struct {
	ID      int    `json:"id"`
	Role    string `json:"role"`
	X       int    `json:"x"`
	Y       int    `json:"y"`
	Checked bool   `json:"checked"`
	Focus   bool   `json:"focus"`
}
type Action struct {
	Kind   string `json:"kind"`
	Target int    `json:"target"`
	Value  string `json:"value,omitempty"`
}
type Batch struct {
	FrameID string   `json:"frame_id"`
	Actions []Action `json:"actions"`
	More    bool     `json:"more,omitempty"`
	Speed   string   `json:"speed,omitempty"`
}
type Item struct {
	Target   int    `json:"target"`
	Status   string `json:"status"`
	Down     int64  `json:"down"`
	Up       int64  `json:"up"`
	Verified int64  `json:"verified"`
}
type Report struct {
	Reason   string `json:"reason,omitempty"`
	Items    []Item `json:"items"`
	Released bool   `json:"released"`
	Ack      int64  `json:"ack"`
	Captures int    `json:"captures"`
	Dropped  int    `json:"dropped"`
}

var ErrApproval = errors.New("single_step_approval_required")

func Pace(s string) (gap, limit int64) {
	switch s {
	case "demo":
		return 400, 4000
	case "balanced":
		return 160, 1600
	case "fast":
		return 60, 600
	}
	return 0, 0
}

// 整段先审。只支持可信只读桥证明无提交能力的原生控件，不采信模型给出的风险标签。
func ValidateActionBatch(raw, id, speed string, controls []Control) (Batch, error) {
	var b Batch
	if len(raw) > 4096 || json.Unmarshal([]byte(raw), &b, json.RejectUnknownMembers(true)) != nil || id == "" || b.FrameID != id || b.Speed != "" || len(b.Actions) < 1 || len(b.Actions) > 8 {
		return Batch{}, ErrApproval
	}
	gap, _ := Pace(speed)
	if gap == 0 {
		return Batch{}, ErrApproval
	}
	byID := map[int]Control{}
	for _, c := range controls {
		if c.ID < 1 || c.X < 0 || c.X >= 1920 || c.Y < 0 || c.Y >= 1080 || byID[c.ID].ID != 0 {
			return Batch{}, ErrApproval
		}
		byID[c.ID] = c
	}
	seen := map[int]bool{}
	for i, a := range b.Actions {
		c, ok := byID[a.Target]
		if !ok || seen[c.ID] {
			return Batch{}, ErrApproval
		}
		seen[c.ID] = true
		switch a.Kind {
		case "click":
			ok = c.Role == "checkbox" && a.Value == ""
		case "double":
			ok = c.Role == "selectword" && a.Value == ""
		case "key":
			ok = i == 0 && c.Focus && c.Role == "checkbox" && a.Value == "Space"
		case "type":
			ok = i == 0 && c.Focus && c.Role == "note" && len(a.Value) > 0 && len(a.Value) <= 96 && strings.IndexFunc(a.Value, func(r rune) bool { return !(unicode.IsLetter(r) || r == ' ') || r > 126 }) < 0
		case "scroll":
			ok = c.Role == "list" && i == len(b.Actions)-1 && (a.Value == "up" || a.Value == "down")
		default:
			ok = false
		}
		if !ok {
			return Batch{}, ErrApproval
		}
	}
	b.Speed = speed
	return b, nil
}
func (r Report) Valid(b Batch, seq int64) bool {
	if !r.Released || r.Ack != seq || len(r.Items) != len(b.Actions) || len(b.Actions) == 0 || len(b.Actions) > 8 || seq < 1 {
		return false
	}
	gap, limit := Pace(b.Speed)
	if gap == 0 {
		return false
	}
	var first, last, verified int64
	halt := false
	for i, item := range r.Items {
		if item.Target != b.Actions[i].Target || halt && item.Status != "aborted" {
			return false
		}
		switch item.Status {
		case "confirmed":
			if item.Down <= 0 || item.Up < item.Down || item.Verified < item.Up || item.Down < verified || last > 0 && item.Down-last < gap*1e6 {
				return false
			}
			if first == 0 {
				first = item.Down
			}
			if item.Verified-first > limit*1e6 {
				return false
			}
			last = item.Down
			verified = item.Verified
		case "skipped":
			if item.Down != 0 || item.Up != 0 || item.Verified <= 0 || item.Verified < verified {
				return false
			}
			verified = item.Verified
		case "aborted":
			if item.Down != 0 || item.Up != 0 || item.Verified != 0 {
				return false
			}
			halt = true
		case "unverified":
			if item.Down <= 0 || item.Down < verified || item.Verified != 0 || item.Up != 0 && item.Up < item.Down || last > 0 && item.Down-last < gap*1e6 {
				return false
			}
			halt = true
		default:
			return false
		}
	}
	return true
}
