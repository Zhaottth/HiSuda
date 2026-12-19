package runtime

import (
	"context"
	"strings"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"github.com/jackc/pgx/v5/pgxpool"
)

// 仅凭受理事务签发的一次性票领取受限输入。新建空上下文，复用唯一 RunAgent。
func RunRoomTurn(ctx context.Context, db *pgxpool.Pool, model ModelInterface, token, ticket []byte, id string) (string, error) {
	var room, session, source, body, release string
	var deadline time.Time
	err := db.QueryRow(ctx, "select * from app.shared_dispatch($1,$2,$3)", token, ticket, id).Scan(&room, &session, &source, &body, &release, &deadline)
	if err != nil {
		return "", err
	}
	a := NewAgent(model)
	a.toolsEnabled = false
	a.sessionID = session
	a.restricted = &ModelRequest{dispatched: true, claimed: new(atomic.Bool), spec: ModelSpec{
		Account: "room-test", Purpose: "room.reply", ModelRef: "room-text", ModelConfigVersion: "room-isolated-v1",
		RequestID: id, RootID: id, RunID: id, InputIDs: []string{source}, SourceSnapshotRef: source,
		RequestSourceManifestRef: source, AudienceScopeRef: room, ReleaseManifestRef: release,
		OutputLimit: 128, Deadline: deadline, OutputMode: "text", Messages: []Message{{Role: "user", Content: body}},
	}}
	results, runErr := a.RunAgent(ctx, body, TurnContext{}, nil)
	var text string
	var tokens int
	if len(results) == 1 {
		e := results[0]
		if e.RequestID == id && e.ProviderRequestID != "" && e.Usage.State == "confirmed" && e.Usage.Input > 0 && e.Usage.Input <= 1024 && e.Usage.Output > 0 && e.Usage.Output <= 128 {
			tokens = e.Usage.Input + e.Usage.Output
			if runErr == nil && ctx.Err() == nil && e.State == "completed" && e.FinishReason == "stop" && e.Call == (ToolCall{}) && utf8.ValidString(e.Text) && len(e.Text) <= 4096 && strings.TrimSpace(e.Text) != "" {
				text = e.Text
			}
		}
	}
	// 取消时也落费用与未知回执。发布资格由同一房间版本和全局租约重新判定。
	persist, cancel := context.WithTimeout(context.WithoutCancel(ctx), 2*time.Second)
	defer cancel()
	var state string
	err = db.QueryRow(persist, "select app.shared_finish($1,$2,$3,$4,$5)", token, ticket, id, text, tokens).Scan(&state)
	return state, err
}
