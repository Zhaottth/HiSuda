package runtime

import (
	"context"
	"encoding/json"
	"errors"
	"strings"

	"github.com/jackc/pgx/v5/pgxpool"
)

// 仅由原运行租约提供。任务、受众和文件位置不能由模型指定。
type TaskContextLease struct {
	Run, Worker string
	Generation  int64
}

type TaskContextQuery struct {
	Ref                           string
	Revision                      int64
	PartRefs                      []string
	Cursor, TokenLimit, Remaining int
}

type TaskContextPage struct {
	Ref             string
	Revision        int64
	SHA256          string
	Brief           json.RawMessage
	JSONL           string
	Checksums       []string
	Next            int
	Complete        bool
	EstimatedTokens int `json:"estimated_tokens"`
}

// ReadTaskContext 首次只取目录。每页重新核权，读取不等于工作者已采用。
func ReadTaskContext(ctx context.Context, pool *pgxpool.Pool, lease TaskContextLease, q TaskContextQuery) (TaskContextPage, error) {
	var raw []byte
	var page TaskContextPage
	budget := min(q.TokenLimit, q.Remaining)
	if budget <= 0 || q.Cursor < 0 || len(q.PartRefs) > 32 || lease.Generation <= 0 {
		return page, errors.New("invalid_context_limit_or_lease")
	}
	err := pool.QueryRow(ctx, "select run.read_task_context($1,$2,$3,$4,$5,$6::text[]::uuid[],$7,$8)", lease.Run, lease.Worker, lease.Generation, optional(q.Ref), q.Revision, q.PartRefs, q.Cursor, budget).Scan(&raw)
	if err != nil {
		return page, dbFailure("read_task_context", err)
	}
	invalid := errors.New("invalid_context_page")
	if json.Unmarshal(raw, &page) != nil || page.Ref == "" || page.Revision < 1 || len(page.SHA256) != 64 || page.EstimatedTokens <= 0 || page.EstimatedTokens > budget {
		return TaskContextPage{}, invalid
	}
	if q.Ref == "" {
		if page.JSONL != "" || len(page.Brief) == 0 || string(page.Brief) == "null" || page.Complete {
			return TaskContextPage{}, invalid
		}
		return page, nil
	}
	if q.Ref != page.Ref || q.Revision != page.Revision || len(page.Checksums) == 0 || page.Complete != (page.Next == 0) || !page.Complete && page.Next <= q.Cursor || page.EstimatedTokens != len(page.JSONL) {
		return TaskContextPage{}, invalid
	}
	lines := page.JSONL
	for _, sum := range page.Checksums {
		line, rest, found := strings.Cut(lines, "\n")
		if !found || !json.Valid([]byte(line)) || digest(line+"\n") != sum {
			return TaskContextPage{}, invalid
		}
		lines = rest
	}
	if lines != "" || q.Cursor == 0 && len(q.PartRefs) == 0 && page.Complete && digest(page.JSONL) != page.SHA256 {
		return TaskContextPage{}, invalid
	}
	return page, nil
}
