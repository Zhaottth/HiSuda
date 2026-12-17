package server

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"
	_ "time/tzdata"
)

// 受限开发域仅开放固定间隔和每天固定时分。按真实 UTC 分钟枚举，跳过不存在的本地时刻。
// 回拨后的两个同名时刻对应不同 UTC 发生项。
type schedule struct {
	zone         *time.Location
	hour, minute int
	interval     time.Duration
	offset       time.Duration
}

func parseSchedule(zone, expr, bot string) (schedule, error) {
	var s schedule
	bad := errors.New("invalid_schedule")
	if zone == "" || zone == "Local" || len(zone) > 80 || strings.Contains(zone, "..") {
		return s, bad
	}
	z, err := time.LoadLocation(zone)
	if err != nil {
		return s, bad
	}
	s.zone = z
	// 固定在秒内分散同批 Bot，重启不改变顺序。
	hash := sha256.Sum256([]byte(strings.ToLower(bot)))
	s.offset = time.Duration(hash[0]) * 3 * time.Millisecond
	if expr == "" {
		return s, nil
	}
	if x, ok := strings.CutPrefix(expr, "@every "); ok {
		d, err := time.ParseDuration(x)
		if err != nil || d < time.Minute || d > 24*time.Hour || d%time.Second != 0 {
			return s, bad
		}
		s.interval = d
		return s, nil
	}
	f := strings.Fields(expr)
	if len(f) != 5 || strings.Join(f[2:], " ") != "* * *" {
		return s, bad
	}
	h, e := strconv.Atoi(f[1])
	m, err := strconv.Atoi(f[0])
	if e != nil || err != nil || m < 0 || m >= 60 || h < 0 || h >= 24 {
		return s, bad
	}
	s.hour, s.minute = h, m
	return s, nil
}

func (s schedule) next(at time.Time) time.Time {
	if s.interval > 0 {
		return at.Add(s.interval)
	}
	for t := at.UTC().Add(-s.offset).Truncate(time.Minute).Add(time.Minute); t.Before(at.Add(72 * time.Hour)); t = t.Add(time.Minute) {
		v := t.In(s.zone)
		if v.Hour() == s.hour && v.Minute() == s.minute {
			return t.Add(s.offset)
		}
	}
	return time.Time{}
}

type automationDefinition struct {
	Version                                                int
	Bot, Input, Timezone, Schedule, Misfire, Overlap, Mode string
	Sources                                                []string
	Reproduction                                           string
	Start, End, Budget, Count                              int64
}

func (c *customers) automation(w http.ResponseWriter, r *http.Request, token []byte) {
	var def automationDefinition
	if !decode(w, r, &def, "version", "bot", "input", "timezone", "schedule", "sources", "start", "end", "budget", "count", "misfire", "overlap", "mode", "reproduction?") {
		return
	}
	var due *time.Time
	s, err := parseSchedule(def.Timezone, def.Schedule, def.Bot)
	if err != nil || def.Version != 1 || !uuid.MatchString(def.Input) || !uuid.MatchString(def.Bot) ||
		def.Start < 1 || def.End <= def.Start || def.End-def.Start > 31*86400 || def.Start > 253402300799 || def.End > 253402300799 ||
		def.Budget <= 0 || def.Budget > 10000000 || def.Count <= 0 || def.Count > 100 ||
		(def.Misfire != "skip" && def.Misfire != "coalesce" && def.Misfire != "catch_up") ||
		(def.Overlap != "skip" && def.Overlap != "queue" && def.Overlap != "replace") ||
		(def.Mode != "off" && def.Mode != "observe" && def.Mode != "auto" && def.Mode != "reproduction") ||
		(def.Mode == "reproduction" && !uuid.MatchString(def.Reproduction)) || (def.Mode != "reproduction" && def.Reproduction != "") ||
		def.Sources == nil || len(def.Sources) > 8 || len(def.Sources) == 0 && def.Schedule == "" {
		reject(w, 422, "invalid_rule")
		return
	}
	seen := map[string]bool{}
	for _, name := range def.Sources {
		if seen[name] || name == "clock" || len(name) > 32 || !keyPattern.MatchString(name) {
			reject(w, 422, "invalid_source")
			return
		}
		seen[name] = true
	}
	if def.Schedule != "" {
		start := time.Unix(def.Start, 0).UTC()
		next := start.Add(s.offset)
		if s.interval == 0 {
			next = s.next(start.Add(-time.Nanosecond))
		}
		if next.IsZero() || next.Unix() >= def.End {
			reject(w, 422, "empty_schedule")
			return
		}
		due = &next
	}
	var result json.RawMessage
	err = c.db.QueryRow(r.Context(), "select app.define_automation($1,$2,$3,$4)", token, r.Header.Get("Idempotency-Key"), def, due).Scan(&result)
	if err != nil {
		failure(w, err)
		return
	}
	reply(w, 201, result)
}

// 通道签名只认证原始请求体，签名方不能修改目标、授权、任务原文或预算。
func (c *customers) automationWebhook(w http.ResponseWriter, r *http.Request) {
	if r.Header.Get("Authorization") != "" || r.Header.Get("Cookie") != "" || r.Header.Get("Origin") != "" ||
		len(r.Header.Values("X-Signature")) != 1 || r.Header.Get("Content-Type") != "application/json" {
		reject(w, 403, "invalid_channel")
		return
	}
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 2048))
	sig, se := hex.DecodeString(r.Header.Get("X-Signature"))
	if err != nil || se != nil || len(sig) != ed25519.SignatureSize {
		reject(w, 403, "invalid_signature")
		return
	}
	var in struct {
		Rule, Source, ID    string
		Revision, Timestamp int64
	}
	// 复用扁平 JSON 的白名单和重复字段检查，发生项幂等键只认已验签的来源 ID。
	r.Body = io.NopCloser(bytes.NewReader(raw))
	r.Header.Set("Idempotency-Key", "signed")
	if !decode(w, r, &in, "rule", "source", "id", "revision", "timestamp") {
		return
	}
	if !uuid.MatchString(in.Rule) || !keyPattern.MatchString(in.ID) || !keyPattern.MatchString(in.Source) || in.Source == "clock" || in.Revision <= 0 ||
		in.Timestamp < time.Now().Unix()-300 || in.Timestamp > time.Now().Unix()+30 {
		reject(w, 422, "invalid_event")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 3*time.Second)
	defer cancel()
	var pub []byte
	if err = c.db.QueryRow(ctx, "select app.channel_public($1,$2)", in.Rule, in.Source).Scan(&pub); err != nil || len(pub) != ed25519.PublicKeySize || !ed25519.Verify(pub, raw, sig) {
		reject(w, 403, "invalid_signature")
		return
	}
	digest := sha256.Sum256(raw)
	var result string
	err = c.db.QueryRow(ctx, "select app.fire_rule($1,$2,$3,$4,$5,$6,null,null,false,$7)", in.Rule, in.Revision, in.Source, in.ID, digest[:], time.Unix(in.Timestamp, 0), pub).Scan(&result)
	if err != nil {
		failure(w, err)
		return
	}
	status := 202
	if result != "accepted" && result != "observed" {
		status = 409
	}
	reply(w, status, map[string]string{"status": result})
}

// 迟到五秒以内仍按时处理。补跑窗口含当前时刻，最多保留最近三个发生项。
func (s schedule) advance(due, now time.Time, misfire string) (time.Time, bool) {
	next := s.next(due)
	if now.Sub(due) <= 5*time.Second {
		return next, false
	}
	if s.interval != 0 {
		elapsed := now.Sub(due) / s.interval
		if misfire == "catch_up" {
			if elapsed < 3 {
				return next, false
			}
			return due.Add((elapsed - 2) * s.interval), true
		}
		return due.Add((elapsed + 1) * s.interval), misfire == "skip"
	}
	if misfire != "catch_up" {
		return s.next(now), misfire == "skip"
	}
	// 每日规则按实际发生项滑动窗口，覆盖回拨双时刻和春季缺口。超出规则最长有效期交库内判过期。
	if now.Sub(due) > 31*24*time.Hour {
		return s.next(now), true
	}
	first, second, third := due, next, s.next(next)
	for !third.After(now) {
		fourth := s.next(third)
		if fourth.IsZero() || fourth.After(now) {
			break
		}
		first, second, third = second, third, fourth
	}
	if first.After(due) {
		return first, true
	}
	return next, false
}

// 每次只处理有限到期项，周期推进与受理同事务。并发服务以库内实际 due 做 CAS。
func (c *customers) tickRules(ctx context.Context) error {
	var batch []struct {
		ID, Bot, Timezone, Schedule, Misfire string
		Revision                             int64
		Due, Now                             time.Time
	}
	if err := c.db.QueryRow(ctx, "select app.due_rules()").Scan(&batch); err != nil {
		return err
	}
	var issue error
	for _, r := range batch {
		s, err := parseSchedule(r.Timezone, r.Schedule, r.Bot)
		if err != nil {
			issue = err
			continue
		}
		due := r.Due.UTC()
		next, skip := s.advance(due, r.Now, r.Misfire)
		if !next.After(due) {
			issue = errors.New("nonadvancing_timer")
			continue
		}
		key := due.Format(time.RFC3339Nano)
		hash := sha256.Sum256([]byte(key))
		var outcome string
		if err = c.db.QueryRow(ctx, "select app.fire_rule($1,$2,'clock',$3,$4,$5,$5,$6,$7,null)", r.ID, r.Revision, key, hash[:], due, next, skip).Scan(&outcome); err != nil {
			issue = err
		}
	}
	return issue
}

func (c *customers) disableRule(w http.ResponseWriter, r *http.Request, token []byte, rule string) {
	var in struct {
		Version  int
		Revision int64
	}
	if !decode(w, r, &in, "version", "revision") {
		return
	}
	if in.Version != 1 || in.Revision < 1 {
		reject(w, 422, "invalid_revision")
		return
	}
	var out json.RawMessage
	if err := c.db.QueryRow(r.Context(), "select app.disable_rule($1,$2,$3,$4)", token, rule, in.Revision, r.Header.Get("Idempotency-Key")).Scan(&out); err != nil {
		failure(w, err)
		return
	}
	reply(w, 200, out)
}
