package server

import (
	"context"
	"encoding/json"
	"fmt"
	"github.com/jackc/pgx/v5"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

func (c *customers) messages(w http.ResponseWriter, r *http.Request, token []byte, parts []string) {
	var result json.RawMessage
	if parts[3] == "read" {
		if len(parts) != 4 || r.Method != "PUT" {
			reject(w, 404, "not_found")
			return
		}
		var in struct {
			Version int
			Seq     int64 `json:"last_read_seq"`
			Cursor  string
		}
		if !decode(w, r, &in, "version", "last_read_seq", "cursor") {
			return
		}
		if in.Version != 1 || in.Seq < 1 || in.Cursor == "" {
			reject(w, 422, "invalid_read")
			return
		}
		if err := c.db.QueryRow(r.Context(), "select app.room_feed($1,$2,$3,$4)", token, parts[2], in.Cursor, in.Seq).Scan(&result); err != nil {
			failure(w, err)
			return
		}
		reply(w, 200, result)
		return
	}
	search := r.Method == "POST" && len(parts) == 5 && parts[4] == "search"
	if r.Method == "GET" && len(parts) == 4 || search {
		var query struct {
			Version int
			Term    string
		}
		if search {
			if !decode(w, r, &query, "version", "term") {
				return
			}
			query.Term = strings.TrimSpace(query.Term)
			if query.Version != 1 || query.Term == "" || len(query.Term) > 256 || strings.ContainsRune(query.Term, 0) {
				reject(w, 422, "invalid_search")
				return
			}
		}
		var marker, after any
		if len(r.Header.Values("Snapshot-Cursor"))+len(r.Header.Values("After-Seq")) > 0 {
			cursor := r.Header.Get("Snapshot-Cursor")
			n, err := strconv.ParseInt(r.Header.Get("After-Seq"), 10, 64)
			if err != nil || n < 1 || len(r.Header.Values("After-Seq")) != 1 || len(r.Header.Values("Snapshot-Cursor")) != 1 || cursor == "" || len(cursor) > 128 {
				reject(w, 422, "invalid_pagination")
				return
			}
			marker, after = cursor, n
		}
		err := pgx.BeginTxFunc(r.Context(), c.db, pgx.TxOptions{IsoLevel: pgx.RepeatableRead}, func(tx pgx.Tx) error {
			if search {
				return tx.QueryRow(r.Context(), "select app.search_messages($1,$2,$3,$4,$5)", token, parts[2], query.Term, marker, after).Scan(&result)
			}
			return tx.QueryRow(r.Context(), "select app.room_feed($1,$2,$3,null,$4)", token, parts[2], marker, after).Scan(&result)
		})
		if err != nil {
			failure(w, err)
			return
		}
		reply(w, 200, result)
		return
	}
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
		Version  int
		Body     string
		Parent   *string  `json:"reply_to_id"`
		Mentions []string `json:"mentions"`
	}
	if !decode(w, r, &in, "version", "body", "reply_to_id?", "mentions?") {
		return
	}
	if len(in.Mentions) > 24 || !validBots(in.Mentions) {
		reject(w, 422, "invalid_mentions")
		return
	}
	if in.Version != 1 || (in.Parent != nil && !uuid.MatchString(*in.Parent)) || strings.TrimSpace(in.Body) == "" || len(in.Body) > runtime.MaxInputBytes || strings.ContainsRune(in.Body, 0) {
		reject(w, 422, "invalid_message")
		return
	}
	var account string
	if c.dm != nil {
		account = c.dm.Account()
	}
	// 私聊沿用原合同。群可传空数组表示交由房间按登记名解析。
	query := "select app.accept_message($1,$2,$3,$4,$5,$6,$7)"
	args := []any{token, parts[2], r.Header.Get("Idempotency-Key"), in.Body, account, c.policy.Queue, in.Parent}
	if in.Mentions != nil {
		query = "select app.accept_message($1,$2,$3,$4,$5,$6,$7,$8)"
		args = append(args, in.Mentions)
	}
	if err := c.db.QueryRow(r.Context(), query, args...).Scan(&result); err != nil {
		failure(w, err)
		return
	}
	select {
	case c.messagesReady <- struct{}{}:
	default:
	}
	c.signalRoom(parts[2])
	reply(w, 202, result)
}

// Hints contain no message data. Readers always re-authorize a PG batch.
func (c *customers) signalRoom(room string) {
	c.events.Range(func(k, v any) bool {
		if v == room {
			select {
			case k.(chan struct{}) <- struct{}{}:
			default:
			}
		}
		return true
	})
}

type visibleEvent struct {
	ID, Event string
	Seq       int64
	Data      json.RawMessage
}

// Each subscription owns a small ring of committed references. Admission is
// bounded globally. Never keep a DB connection while waiting on a socket.
type replayWindow struct {
	refs [32]struct {
		id string
		at time.Time
	}
	latest int64
}

func (q *replayWindow) add(e visibleEvent) bool {
	slot := &q.refs[e.Seq%int64(len(q.refs))]
	if slot.id == e.ID && time.Since(slot.at) < time.Minute {
		return false
	}
	slot.id, slot.at = e.ID, time.Now()
	q.latest = e.Seq
	return true
}
func (c *customers) subscribe(w http.ResponseWriter, r *http.Request, token []byte, room string, task bool) {
	feed := "select app.room_feed($1,$2,$3)"
	if task {
		feed = "select app.task_feed($1,$2,$3)"
	}
	marker := r.Header.Get("Last-Event-ID")
	query := r.URL.Query().Get("last_event_id")
	if marker == "" {
		marker = query
	}
	if marker == "" || len(marker) > 128 || len(r.Header.Values("Last-Event-ID")) > 1 || query != "" && marker != query {
		reject(w, 410, "cursor_expired")
		return
	}
	select {
	case c.streams <- struct{}{}:
		defer func() { <-c.streams }()
	default:
		reject(w, 429, "subscriber_limit")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 40*time.Second)
	defer cancel()
	deadline, _ := ctx.Deadline()
	ctrl := http.NewResponseController(w)
	flush := func(data string) bool {
		until := time.Now().Add(2 * time.Second)
		if deadline.Before(until) {
			until = deadline
		}
		if ctrl.SetWriteDeadline(until) != nil {
			return false
		}
		if _, err := fmt.Fprint(w, data); err != nil {
			return false
		}
		if ctrl.Flush() != nil {
			return false
		}
		// An HTTP/2 write deadline also fires between events. Keep the
		// two-second limit on writes only, bounded by the stream lifetime.
		return ctrl.SetWriteDeadline(deadline) == nil
	}
	wake := make(chan struct{}, 1)
	c.events.Store(wake, room)
	defer c.events.Delete(wake)
	started := false
	var ring replayWindow
	poll := time.NewTicker(500 * time.Millisecond)
	defer poll.Stop()
	heartbeat := time.NewTicker(10 * time.Second)
	defer heartbeat.Stop()
	for ctx.Err() == nil {
		var page struct {
			Events []visibleEvent
			High   int64
		}
		err := c.db.QueryRow(ctx, feed, token, room, marker).Scan(&page)
		if err != nil {
			if !started {
				failure(w, err)
			}
			return
		}
		if !started {
			w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
			w.Header().Set("X-Accel-Buffering", "no")
			if !flush("retry: 1000\n\n") {
				return
			}
			started = true
		}
		for _, e := range page.Events {
			if !ring.add(e) {
				continue
			}
			if !flush(fmt.Sprintf("id: %s\nevent: %s\ndata: %s\n\n", e.ID, e.Event, e.Data)) {
				return
			}
			marker = e.ID
		}
		if len(page.Events) > 0 && ring.latest < page.High {
			continue
		}
		select {
		case <-ctx.Done():
			return
		case <-poll.C:
		case <-wake:
		case <-heartbeat.C:
			if !flush(": heartbeat\n\n") {
				return
			}
		}
	}
}

func (c *customers) requestPrediction(w http.ResponseWriter, r *http.Request, token []byte, room string) {
	var in struct {
		Version  int
		Answer   string `json:"answer_message_id"`
		Revision int64  `json:"answer_revision"`
		Nonce    string `json:"editor_nonce"`
	}
	if !decode(w, r, &in, "version", "answer_message_id", "answer_revision", "editor_nonce") {
		return
	}
	if in.Version != 1 || in.Revision < 1 || !uuid.MatchString(in.Answer) || !uuid.MatchString(in.Nonce) {
		reject(w, 422, "invalid_prediction")
		return
	}
	if c.dm == nil {
		reply(w, 200, map[string]string{"state": "skipped", "reason": "unavailable"})
		return
	}
	var result map[string]any
	err := c.db.QueryRow(r.Context(), "select app.request_prediction($1,$2,$3,$4,$5,$6,$7,$8)", token, room, in.Answer, in.Revision,
		digest(in.Nonce), r.Header.Get("Idempotency-Key"), c.dm.Account(), c.policy.Queue).Scan(&result)
	if err != nil {
		failure(w, err)
		return
	}
	if result["state"] == "pending" {
		select {
		case c.predictionsReady <- struct{}{}:
		default:
		}
		reply(w, 202, result)
		return
	}
	reply(w, 200, result)
}

func (c *customers) predictionStatus(w http.ResponseWriter, r *http.Request, token []byte, parts []string) {
	editor := r.Header.Get("Editor-Nonce")
	if len(r.Header.Values("Editor-Nonce")) != 1 || !uuid.MatchString(editor) {
		reject(w, 422, "invalid_editor")
		return
	}
	action, value := "status", ""
	pool := c.db
	switch {
	case len(parts) == 3 && r.Method == "GET":
	case len(parts) == 4 && r.Method == "POST" && parts[3] == "cancel":
		var in struct {
			Version int
			Reason  string
		}
		if !decode(w, r, &in, "version", "reason") {
			return
		}
		if in.Version != 1 {
			reject(w, 422, "invalid_version")
			return
		}
		switch in.Reason {
		case "edit", "dismissed", "inactive", "expired", "changed", "offline":
			action, value = "cancel", in.Reason
			pool = c.control
		default:
			reject(w, 422, "invalid_cancel")
			return
		}
	case len(parts) == 4 && r.Method == "POST" && parts[3] == "feedback":
		var in struct {
			Version int
			Event   string
		}
		if !decode(w, r, &in, "version", "event") {
			return
		}
		if in.Version != 1 {
			reject(w, 422, "invalid_version")
			return
		}
		switch in.Event {
		case "shown", "accepted", "dismissed", "sent_edited", "sent_unchanged":
			action, value = "feedback", in.Event
		default:
			reject(w, 422, "invalid_feedback")
			return
		}
	default:
		reject(w, 404, "not_found")
		return
	}
	var result json.RawMessage
	if err := pool.QueryRow(r.Context(), "select app.prediction_status($1,$2,$3,$4,$5,$6)", token, parts[2],
		digest(editor), action, value, r.Header.Get("Idempotency-Key")).Scan(&result); err != nil {
		failure(w, err)
		return
	}
	reply(w, 200, result)
}

func (c *customers) task(w http.ResponseWriter, r *http.Request, token []byte, parts []string) {
	var data json.RawMessage
	if r.Method == "GET" && (len(parts) == 3 || parts[3] == "progress") {
		markers := r.Header.Values("Snapshot-Cursor")
		if markers != nil && (len(parts) != 4 || len(markers) != 1 || markers[0] == "" || len(markers[0]) > 128) {
			reject(w, 410, "cursor_expired")
			return
		}
		if e := pgx.BeginTxFunc(r.Context(), c.db, pgx.TxOptions{IsoLevel: pgx.RepeatableRead}, func(tx pgx.Tx) error {
			// Validate an optional resume marker against the same audience and snapshot.
			if markers != nil {
				if _, err := tx.Exec(r.Context(), "select app.task_feed($1,$2,$3)", token, parts[2], markers[0]); err != nil {
					return err
				}
			}
			return tx.QueryRow(r.Context(), "select app.task_feed($1,$2,null)", token, parts[2]).Scan(&data)
		}); e != nil {
			failure(w, e)
			return
		}
	} else if r.Method == "POST" && len(parts) == 4 && (parts[3] == "pause" || parts[3] == "resume" || parts[3] == "cancel" || parts[3] == "totop") {
		var in struct {
			Version  int
			Expected int64  `json:"expected_revision"`
			Pause    *int64 `json:"pause_revision"`
		}
		if !decode(w, r, &in, "version", "expected_revision", "pause_revision?") {
			return
		}
		if in.Version != 1 || in.Expected < 1 || (parts[3] == "resume") != (in.Pause != nil) {
			reject(w, 422, "invalid_task_control")
			return
		}
		if e := c.control.QueryRow(r.Context(), "select app.manage_task($1,$2,$3,$4,$5,$6)", token, parts[2], r.Header.Get("Idempotency-Key"), parts[3], in.Expected, in.Pause).Scan(&data); e != nil {
			failure(w, e)
			return
		}
		c.signalRoom(parts[2])
	} else {
		reject(w, 404, "not_found")
		return
	}
	reply(w, 200, data)
}
