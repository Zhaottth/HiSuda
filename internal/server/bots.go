package server

import (
	"encoding/json"
	"net/http"
	"regexp"
	"strings"
)

var uuid = regexp.MustCompile("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")

func (c *customers) bots(w http.ResponseWriter, r *http.Request, token []byte) {
	var data json.RawMessage
	var err error
	switch {
	case r.Method == "GET" && (r.URL.Path == "/api/bots" || strings.HasPrefix(r.URL.Path, "/api/bots/")):
		var id any
		if r.URL.Path != "/api/bots" {
			s := strings.TrimPrefix(r.URL.Path, "/api/bots/")
			if !uuid.MatchString(s) {
				reject(w, 404, "not_found")
				return
			}
			id = s
		}
		err = c.db.QueryRow(r.Context(), "select app.customer_bots($1,$2)", token, id).Scan(&data)
		if err != nil {
			failure(w, err)
			return
		}
		reply(w, 200, map[string]any{"version": 1, "bots": data})
	case r.Method == "POST" && r.URL.Path == "/api/bots":
		var in struct {
			Version int
			Name    string
		}
		if !decode(w, r, &in, "version", "name") {
			return
		}
		if in.Version != 1 {
			reject(w, 422, "invalid_version")
			return
		}
		err = c.db.QueryRow(r.Context(), "select app.create_bot($1,$2,$3)", token, r.Header.Get("Idempotency-Key"), strings.TrimSpace(in.Name)).Scan(&data)
		if err != nil {
			failure(w, err)
			return
		}
		reply(w, 201, map[string]any{"version": 1, "bot": data})
	default:
		reject(w, 404, "not_found")
	}
}
