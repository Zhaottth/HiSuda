package server

import (
	"bytes"
	"encoding/hex"
	"net/http"
	"regexp"
	"strings"
)

var phoneTarget = regexp.MustCompile(`^\+[1-9][0-9]{7,14}$`)

func (c *customers) link(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if len(c.channels) == 0 {
		reject(w, 503, "channel_unconfigured")
		return
	}
	var token []byte
	if items := r.CookiesNamed(sessionCookie); len(items) == 1 && len(items[0].Value) == 64 {
		token = digest(items[0].Value)
	}
	if strings.HasSuffix(r.URL.Path, "/finish") {
		c.finishLink(w, r, token)
		return
	}
	var in struct {
		Version                      int
		Channel, Action, Target, Bot string
	}
	if !decode(w, r, &in, "version", "channel", "action", "target?", "bot?") {
		return
	}
	kind := "login"
	switch in.Action {
	case "login", "recover":
		token = nil
	case "bind", "replace", "unbind":
	case "payment", "revoke_payment":
		kind = "payment"
	case "connection", "revoke_connection":
		kind = "connection"
	default:
		reject(w, 422, "invalid_action")
		return
	}
	key := in.Channel + "/" + kind
	driver, ok := c.channels[key]
	if !ok || driver.Verify == nil || driver.Start == nil || driver.Issuer == "" || driver.Audience == "" {
		reject(w, 503, "channel_unconfigured")
		return
	}
	if in.Version != 1 || (kind == "connection" && !uuid.MatchString(in.Bot)) || (kind != "connection" && in.Bot != "") ||
		(in.Channel == "sms" && !phoneTarget.MatchString(in.Target)) || (in.Channel == "email" && loginTarget(in.Target, "login") == nil) ||
		(in.Channel != "sms" && in.Channel != "email" && in.Target != "") {
		reject(w, 422, "invalid_target")
		return
	}
	state := nonce() + nonce()
	target := strings.ToLower(in.Target)
	ctx := r.Context()
	// 先落唯一回执。投递超时保留 unknown，相同键不再次投递。
	_, err := c.db.Exec(ctx, "select app.link_start($1,$2,$3,$4,$5,$6,$7,$8,$9)", token, digest(r.Header.Get("Idempotency-Key")), digest(state), in.Channel, in.Action, digest(target), in.Bot, driver.Issuer, driver.Audience)
	if err != nil {
		failure(w, err)
		return
	}
	if driver.Start(ctx, target, state, linkNonce(state)) != nil {
		reject(w, 503, "delivery_unknown")
		return
	}
	if _, err = c.db.Exec(ctx, "select app.link_sent($1)", digest(state)); err != nil {
		failure(w, err)
		return
	}
	reply(w, 200, map[string]any{"version": 1, "state": state, "delivery": "testing", "expires_in": 120})
}

func linkNonce(state string) string { return hex.EncodeToString(digest("identity/" + state)) }

func (c *customers) finishLink(w http.ResponseWriter, r *http.Request, token []byte) {
	var in struct {
		Version     int
		State, Code string
	}
	if !decode(w, r, &in, "version", "state", "code") {
		return
	}
	if in.Version != 1 || len(in.State) != 64 || in.Code == "" || len(in.Code) > 1024 {
		reject(w, 422, "invalid_proof")
		return
	}
	ctx := r.Context()
	var channel, kind, issuer, audience string
	var target []byte
	ticket := nonce() + nonce()
	// 占用 challenge 后才兑换，失败和未知都禁止重兑。
	err := c.db.QueryRow(ctx, "select * from app.link_claim($1,$2,$3,$4)", token, digest(in.State), digest(ticket), digest(in.State+"/"+in.Code)).Scan(&channel, &kind, &target, &issuer, &audience)
	if err != nil {
		failure(w, err)
		return
	}
	driver, ok := c.channels[channel+"/"+kind]
	if !ok || driver.Verify == nil || issuer != driver.Issuer || audience != driver.Audience {
		reject(w, 503, "channel_unconfigured")
		return
	}
	a, err := driver.Verify(ctx, in.State, in.Code)
	if err != nil || a.Nonce != linkNonce(in.State) || a.Issuer != issuer || a.Audience != audience || len(a.Subject) > 512 || strings.TrimSpace(a.Subject) == "" ||
		(channel == "email" || channel == "sms") && !bytes.Equal(target, digest(a.Subject)) {
		reject(w, 401, "authentication_failed")
		return
	}
	// 域名、应用和 subject 一起确定身份。展示邮箱不参与查询。
	subject := digest(strings.Join([]string{channel, issuer, audience, a.Subject}, "\x00"))
	session := nonce() + nonce()
	var result string
	err = c.db.QueryRow(ctx, "select app.link_finish($1,$2,$3,$4)", token, digest(ticket), subject, digest(session)).Scan(&result)
	if err != nil {
		failure(w, err)
		return
	}
	if result == "session" {
		http.SetCookie(w, cookie(session, 1800))
	}
	reply(w, 200, map[string]any{"version": 1, "result": result, "purpose": kind})
}
