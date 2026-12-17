package server

import (
	"encoding/json"
	"net/http"
	"strings"
)

// 群只接受本站已核实的永久 Bot。受限会话接通前没有邀请真人的入口。
func (c *customers) group(w http.ResponseWriter, r *http.Request, token []byte, room string) {
	var out json.RawMessage
	var err error
	k := r.Header.Get("Idempotency-Key")
	if r.Method == "GET" && room == "" {
		// 仅返回本人有权访问的房间与付款通知，不将通知写入群消息流。
		err = c.db.QueryRow(r.Context(), "select app.personal_groups($1)", token).Scan(&out)
	} else if room == "" {
		var in struct {
			Version int
			Title   string
			Bots    []string
		}
		if !decode(w, r, &in, "version", "title", "bots") {
			return
		}
		in.Title = strings.TrimSpace(in.Title)
		if in.Version != 1 || len(in.Bots) < 1 || len(in.Bots) > 6 || in.Title == "" || len([]rune(in.Title)) > 64 || !validBots(in.Bots) {
			reject(w, 422, "invalid_group")
			return
		}
		err = c.db.QueryRow(r.Context(), "select app.create_group($1,$2,$3,$4)", token, k, in.Title, in.Bots).Scan(&out)
	} else {
		var in struct {
			Version int
			Message string `json:"message_id"`
			Emoji   string
			Active  bool
		}
		if !decode(w, r, &in, "version", "message_id", "emoji", "active") {
			return
		}
		if in.Version != 1 || !uuid.MatchString(in.Message) {
			reject(w, 422, "invalid_reaction")
			return
		}
		err = c.db.QueryRow(r.Context(), "select app.react($1,$2,$3,$4,$5,$6)", token, room, k, in.Message, in.Emoji, in.Active).Scan(&out)
	}
	if err != nil {
		failure(w, err)
		return
	}
	reply(w, 200, out)
}

// 每次只改一名搭档。移除整群是独立操作，不接受目标成员。
func (c *customers) changeGroup(w http.ResponseWriter, r *http.Request, token []byte, room string) {
	var in struct {
		Version   int
		Operation string
		Bot       string `json:"bot_id"`
		Revision  int64  `json:"expected_revision"`
	}
	if !decode(w, r, &in, "version", "operation", "bot_id", "expected_revision") {
		return
	}
	switch {
	case in.Version != 1 || in.Revision < 1:
		reject(w, 422, "invalid_group")
		return
	case in.Operation == "archive" && in.Bot == "":
	case (in.Operation == "add" || in.Operation == "remove") && uuid.MatchString(in.Bot):
	default:
		reject(w, 422, "invalid_group")
		return
	}
	var out json.RawMessage
	if err := c.db.QueryRow(r.Context(), "select app.change_group($1,$2,$3,$4,$5,nullif($6::text,'')::uuid)", token, room, r.Header.Get("Idempotency-Key"), in.Revision, in.Operation, in.Bot).Scan(&out); err != nil {
		failure(w, err)
		return
	}
	reply(w, 200, out)
}

func validBots(ids []string) bool {
	for _, id := range ids {
		if !uuid.MatchString(id) {
			return false
		}
	}
	return true
}
