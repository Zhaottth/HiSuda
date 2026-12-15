package server

import (
	"encoding/json"
	"net/http"
	"strings"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

func (c *customers) messages(w http.ResponseWriter, r *http.Request, token []byte, parts []string) {
	var result json.RawMessage
	if r.Method == "GET" && len(parts) == 5 && uuid.MatchString(parts[4]) {
		if err := c.db.QueryRow(r.Context(), "select app.read_message($1,$2,$3)", token, parts[2], parts[4]).Scan(&result); err != nil {
			failure(w, err)
			return
		}
		reply(w, 200, result)
		return
	}
	if r.Method != "POST" || len(parts) != 4 {
		reject(w, 404, "not_found")
		return
	}
	var in struct {
		Version int
		Body    string
	}
	if !decode(w, r, &in, "version", "body") {
		return
	}
	if in.Version != 1 || strings.TrimSpace(in.Body) == "" || len(in.Body) > runtime.MaxInputBytes || strings.ContainsRune(in.Body, 0) {
		reject(w, 422, "invalid_message")
		return
	}
	var account string
	if c.dm != nil {
		account = c.dm.Account()
	}
	if err := c.db.QueryRow(r.Context(), "select app.accept_message($1,$2,$3,$4,$5,$6)", token, parts[2], r.Header.Get("Idempotency-Key"), in.Body, account, c.policy.Queue).Scan(&result); err != nil {
		failure(w, err)
		return
	}
	select {
	case c.messagesReady <- struct{}{}:
	default:
	}
	reply(w, 202, result)
}
