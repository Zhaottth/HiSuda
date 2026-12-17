package server

import (
	"encoding/json"
	"net/http"
	"net/mail"
	"strings"
)

func loginTarget(s, flow string) []byte {
	if len(s) > 254 || flow != "register" && flow != "login" || strings.TrimSpace(s) != s {
		return nil
	}
	a, e := mail.ParseAddress(s)
	if e != nil || a.Address != s {
		return nil
	}
	return digest(strings.ToLower(s))
}

func (c *customers) challenge(w http.ResponseWriter, r *http.Request) {
	var in struct {
		Version                 int
		Channel, Purpose, Email string
	}
	if !decode(w, r, &in, "version", "channel", "purpose", "email") {
		return
	}
	if in.Channel != "password" {
		reject(w, 503, "channel_unconfigured")
		return
	}
	addr := loginTarget(in.Email, in.Purpose)
	if in.Version != 1 || addr == nil {
		reject(w, 422, "invalid_challenge")
		return
	}
	proof := nonce() + nonce()
	_, err := c.db.Exec(r.Context(), "select app.password_challenge($1,$2,$3,$4)", addr, digest(proof), in.Purpose, r.Header.Get("Idempotency-Key"))
	if err != nil {
		failure(w, err)
		return
	}
	reply(w, 200, map[string]any{"version": 1, "challenge": proof, "delivery": "not_required", "expires_in": 120})
}
func (c *customers) password(w http.ResponseWriter, r *http.Request) {
	var in struct {
		Version                                        int
		Email, Purpose, Challenge, Password, Agreement string
	}
	if !decode(w, r, &in, "version", "email", "purpose", "challenge", "password", "agreement") {
		return
	}
	addr := loginTarget(in.Email, in.Purpose)
	if in.Version != 1 || addr == nil || len(in.Challenge) != 64 || len(in.Password) < 12 || len(in.Password) > 256 || in.Purpose == "register" && in.Agreement != "dev-1" {
		reject(w, 422, "invalid_credentials_form")
		return
	}
	select {
	case c.passwords <- struct{}{}:
		defer func() { <-c.passwords }()
	default:
		reject(w, 429, "authentication_busy")
		return
	}
	ctx := r.Context()
	proof := digest(in.Challenge)
	var record string
	if err := c.db.QueryRow(ctx, "select app.password_record($1,$2,$3)", addr, proof, in.Purpose).Scan(&record); err != nil {
		failure(w, err)
		return
	}
	hash := passwordProof(in.Password, record, in.Purpose == "register")
	token := nonce() + nonce()
	var tenant string
	err := c.db.QueryRow(ctx, "select app.password_session($1,$2,$3,$4,$5,$6)", addr, proof, in.Purpose, hash, digest(token), in.Agreement).Scan(&tenant)
	if err != nil {
		failure(w, err)
		return
	}
	switch tenant {
	case "denied":
		reject(w, 401, "authentication_failed")
	case "conflict":
		reject(w, 409, "identity_conflict")
	default:
		http.SetCookie(w, cookie(token, 1800))
		reply(w, 200, map[string]any{"version": 1, "tenants": []string{tenant}})
	}
}

func (c *customers) preferences(w http.ResponseWriter, r *http.Request, token []byte) {
	var in struct {
		Version  int
		Expected int64           `json:"expected_revision"`
		Target   json.RawMessage `json:"primary_bot_id"`
		Mobile   *string         `json:"mobile_start"`
		Mood     *bool           `json:"show_mood"`
		Reduced  *bool           `json:"reduce_motion"`
		Predict  *bool           `json:"composer_prediction_enabled"`
		Feedback *bool           `json:"composer_feedback_enabled"`
	}
	var key any
	var target *string
	var clearPrimary bool
	if r.Method == "PATCH" {
		if !decode(w, r, &in, "version", "expected_revision", "primary_bot_id?", "reduce_motion?", "composer_prediction_enabled?", "composer_feedback_enabled?", "mobile_start?", "show_mood?") {
			return
		}
		fields := 0
		for _, present := range []bool{in.Target != nil, in.Reduced != nil, in.Predict != nil, in.Feedback != nil, in.Mobile != nil, in.Mood != nil} {
			if present {
				fields++
			}
		}
		if (in.Predict != nil && *in.Predict || in.Feedback != nil && *in.Feedback) && c.dm == nil {
			reject(w, 403, "prediction_unavailable")
			return
		}
		clearPrimary = string(in.Target) == "null"
		if in.Version != 1 || in.Expected < 1 || fields != 1 || in.Target != nil && !clearPrimary && (json.Unmarshal(in.Target, &target) != nil || target == nil || !uuid.MatchString(*target)) {
			reject(w, 422, "invalid_preference")
			return
		}
		key = r.Header.Get("Idempotency-Key")
	}
	var result map[string]any
	if err := c.db.QueryRow(r.Context(), "select app.preferences($1,$2,$3,$4,$5,$6,$7,$8,$9,$10)", token, key, in.Expected, target, in.Reduced, in.Predict, in.Feedback, clearPrimary, in.Mobile, in.Mood).Scan(&result); err != nil {
		failure(w, err)
		return
	}
	if c.dm == nil {
		result["composer_available"] = false
	}
	reply(w, 200, result)
}
