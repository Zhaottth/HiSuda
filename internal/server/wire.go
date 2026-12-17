package server

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"regexp"
	"strings"
	"unicode/utf8"
)

var keyPattern = regexp.MustCompile("^[A-Za-z0-9._-]{1,128}$")

func nonce() string {
	var data [16]byte
	rand.Read(data[:])
	return hex.EncodeToString(data[:])
}
func reply(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	if err := json.NewEncoder(w).Encode(v); err != nil {
		return
	}
}
func reject(w http.ResponseWriter, status int, code string) {
	reply(w, status, map[string]any{"error": map[string]any{"code": code, "message": http.StatusText(status), "request_id": w.Header().Get("X-Request-ID"), "retryable": false}})
}

// The wire contract permits a flat object with exact, unique field names.
func decode(w http.ResponseWriter, r *http.Request, v any, fields ...string) bool {
	return decodeLimit(w, r, v, 4096, fields...)
}

func decodeLimit(w http.ResponseWriter, r *http.Request, v any, limit int64, fields ...string) bool {
	if r.Header.Get("Content-Type") != "application/json" || len(r.Header.Values("Idempotency-Key")) != 1 || !keyPattern.MatchString(r.Header.Get("Idempotency-Key")) {
		reject(w, 422, "invalid_headers")
		return false
	}
	b, err := io.ReadAll(http.MaxBytesReader(w, r.Body, limit))
	var size *http.MaxBytesError
	if errors.As(err, &size) {
		reject(w, 413, "payload_too_large")
		return false
	}
	ok := err == nil && utf8.Valid(b)
	allowed := map[string]bool{}
	for _, k := range fields {
		allowed[strings.TrimSuffix(k, "?")] = !strings.HasSuffix(k, "?")
	}
	d := json.NewDecoder(bytes.NewReader(b))
	t, e := d.Token()
	ok = ok && e == nil && t == json.Delim('{')
	for ok && d.More() {
		name, e := d.Token()
		k, _ := name.(string)
		var val json.RawMessage
		_, known := allowed[k]
		// 只有成员显式清除主搭档时允许 null，缺省字段仍保持原值。
		clearPrimary := r.Method == "PATCH" && r.URL.Path == "/api/account" && k == "primary_bot_id"
		ok = e == nil && known && d.Decode(&val) == nil && (string(val) != "null" || clearPrimary)
		delete(allowed, k)
	}
	for _, required := range allowed {
		if required {
			ok = false
		}
	}
	if !ok || json.Unmarshal(b, v) != nil {
		reject(w, 422, "invalid_body")
		return false
	}
	return true
}
