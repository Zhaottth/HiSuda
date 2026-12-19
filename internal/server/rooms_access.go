package server

import (
	"encoding/json"
	"net/http"
	"strconv"
	"strings"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

// 关闭新派发后，仍允许原主人按序号读取切换前的私人原文。
func (c *customers) personalArchive(w http.ResponseWriter, r *http.Request, token []byte, room string) {
	var after int64
	var err error
	if r.URL.RawQuery != "" {
		after, err = strconv.ParseInt(r.URL.Query().Get("after"), 10, 64)
	}
	if err != nil || after < 0 || !uuid.MatchString(room) {
		reject(w, 422, "invalid_history")
		return
	}
	var result json.RawMessage
	if err = c.db.QueryRow(r.Context(), "select app.personal_archive($1,$2,$3)", token, room, after).Scan(&result); err != nil {
		failure(w, err)
		return
	}
	reply(w, 200, result)
}

func (c *customers) sharedRoom(w http.ResponseWriter, r *http.Request, token []byte) {
	var in struct {
		Version  int    `json:"version"`
		Action   string `json:"action"`
		Room     string `json:"room"`
		Target   string `json:"target,omitempty"`
		Role     string `json:"role,omitempty"`
		Invite   string `json:"invite,omitempty"`
		Bot      string `json:"bot,omitempty"`
		Body     string `json:"body,omitempty"`
		Revision int64  `json:"revision,omitempty"`
		Payer    string `json:"payer,omitempty"`
		Budget   int    `json:"budget,omitempty"`
	}
	if !decode(w, r, &in, "version", "action", "room?", "target?", "role?", "invite?", "bot?", "body?", "revision?", "payer?", "budget?") {
		return
	}
	if in.Version != 1 || len(in.Body) > runtime.MaxInputBytes || ((in.Action == "post" || in.Action == "turn") && strings.TrimSpace(in.Body) == "") {
		reject(w, 422, "invalid_room_request")
		return
	}
	data, _ := json.Marshal(in)
	var result struct {
		State, Room, Actor, Invite, Dispatch string
		Revision                             int64
		Posts                                json.RawMessage
	}
	// 派发票不经过客户端，不把历史或旧 idempotency 回执当作新许可。
	ticket := nonce() + nonce()
	err := c.db.QueryRow(r.Context(), "select app.shared_access($1,$2,$3,$4)", token, r.Header.Get("Idempotency-Key"), data, digest(ticket)).Scan(&result)
	if err != nil {
		failure(w, err)
		return
	}
	if result.Dispatch != "" {
		result.State, err = runtime.RunRoomTurn(r.Context(), c.db, c.shared, token, digest(ticket), result.Dispatch)
		if err != nil {
			failure(w, err)
			return
		}
	}
	switch result.State {
	case "revoked":
		reject(w, 403, "room_revoked")
	case "unknown", "dispatched", "prepared":
		reject(w, 503, "operation_unconfirmed")
	default:
		reply(w, 200, map[string]any{"version": 1, "room": result.Room, "actor": result.Actor, "invite": result.Invite, "revision": result.Revision, "state": result.State, "posts": result.Posts})
	}
}
