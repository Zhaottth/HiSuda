package server

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
)

// 受控开发端只报告能力。登记本身不授予观看、输入或系统权限。
func (c *customers) devices(w http.ResponseWriter, r *http.Request, token []byte, parts []string) {
	if len(parts) == 2 && uuid.MatchString(parts[0]) && parts[1] == "demo" {
		c.demo(w, r, token, parts[0])
		return
	}
	if len(parts) == 2 && uuid.MatchString(parts[0]) && parts[1] == "desktop" {
		c.desktop(w, r, token, parts[0])
		return
	}
	var data json.RawMessage
	if r.Method == "GET" && len(parts) == 0 {
		if err := c.db.QueryRow(r.Context(), "select app.customer_devices($1)", token).Scan(&data); err != nil {
			failure(w, err)
			return
		}
		reply(w, 200, data)
		return
	}
	var in struct {
		Version                 int
		Capabilities            []string
		Epoch                   int64 `json:"control_epoch"`
		Action, Purpose, Ticket string
	}
	var target any
	var proof []byte
	op := "register"
	fields := []string{"version", "capabilities"}
	if r.Method != "POST" || !(len(parts) == 0 || len(parts) == 2 && uuid.MatchString(parts[0])) {
		reject(w, 404, "not_found")
		return
	}
	if len(parts) == 2 {
		target = parts[0]
		fields = []string{"version", "control_epoch"}
		switch parts[1] {
		case "control":
			op = "control"
			fields = append(fields, "action")
		case "tickets", "redeem":
			op = "ticket"
			fields = append(fields, "purpose")
			if parts[1] == "redeem" {
				op = "redeem"
				fields = append(fields, "ticket")
			}
		default:
			reject(w, 404, "not_found")
			return
		}
	}
	if !decode(w, r, &in, fields...) {
		return
	}
	if in.Version != 1 || target != nil && in.Epoch < 1 || op == "control" && in.Action != "handback" && in.Action != "revoke" ||
		(op == "ticket" || op == "redeem") && in.Purpose != "view" && in.Purpose != "control" {
		reject(w, 422, "invalid_device_request")
		return
	}
	key := r.Header.Get("Idempotency-Key")
	pool := c.db
	if op == "control" {
		pool = c.control
	}
	if op == "ticket" {
		// 同一登录、原键和用途才能重建同一短票。数据库只接收摘要。
		session, err := r.Cookie(sessionCookie)
		if err != nil {
			reject(w, 401, "login_required")
			return
		}
		mac := hmac.New(sha256.New, []byte(session.Value))
		fmt.Fprintf(mac, "device/v1/%s/%d/%s/%s", parts[0], in.Epoch, in.Purpose, key)
		in.Ticket = hex.EncodeToString(mac.Sum(nil))
	}
	if op == "ticket" || op == "redeem" {
		if len(in.Ticket) != 64 {
			reject(w, 422, "invalid_ticket")
			return
		}
		proof = digest(in.Ticket)
	}
	if op == "control" {
		op = in.Action
	}
	err := pool.QueryRow(r.Context(), "select app.device_command($1,$2,$3,$4,$5,$6,$7,$8)", token, op, target, key, in.Epoch, in.Capabilities, in.Purpose, proof).Scan(&data)
	if err != nil {
		failure(w, err)
		return
	}
	if op == "ticket" {
		var issued map[string]json.RawMessage
		if json.Unmarshal(data, &issued) != nil {
			reject(w, 503, "invalid_device_receipt")
			return
		}
		encoded, err := json.Marshal(in.Ticket)
		if err != nil {
			reject(w, 503, "invalid_device_ticket")
			return
		}
		issued["ticket"] = encoded
		reply(w, 200, issued)
		return
	}
	reply(w, 200, data)
}
