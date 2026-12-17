package runtime

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"strings"

	"github.com/jackc/pgx/v5/pgconn"
)

type planCommand struct {
	Schema       int             `json:"schema_version"`
	Task         *string         `json:"task_id"`
	TaskRevision int64           `json:"expected_task_revision"`
	PlanRevision int64           `json:"expected_plan_revision"`
	Operations   []planOperation `json:"operations"`
	Reason       string          `json:"reason,omitempty"`
}
type planOperation struct {
	Op      string    `json:"op"`
	ID      string    `json:"step_id,omitempty"`
	After   *string   `json:"after_step_id,omitempty"`
	Step    *planStep `json:"step,omitempty"`
	Changes *planStep `json:"changes,omitempty"`
}
type planStep struct {
	ID       string `json:"step_id,omitempty"`
	Title    string `json:"title,omitempty"`
	Status   string `json:"status,omitempty"`
	Evidence []struct {
		Kind string
		ID   string
	} `json:"evidence_refs,omitempty"`
	Completed *int64 `json:"completed_units"`
	Total     *int64 `json:"total_units"`
	Unit      string
}

func registerPlan() registeredTool {
	const schema = `{"type":"object","properties":{"schema_version":{"type":"integer","enum":[1]},"task_id":{"type":["string","null"]},"expected_task_revision":{"type":"integer"},"expected_plan_revision":{"type":"integer"},"operations":{"type":"array","items":{"type":"object","properties":{"op":{"type":"string","enum":["insert","update","move","remove"]},"step_id":{"type":"string"},"after_step_id":{"type":["string","null"]},"step":{"type":"object"},"changes":{"type":"object"}},"required":["op"],"additionalProperties":false}},"reason":{"type":"string"}},"required":["schema_version","task_id","expected_task_revision","expected_plan_revision","operations"],"additionalProperties":false}`
	return registeredTool{spec: ToolSpec{Name: "UpdateTaskPlan", Version: "1", InputSchema: schema, SchemaDigest: digest(schema),
		Executor: "runtime", Scope: "task.plan", Target: "current_task.plan", Metering: "free", SideEffectClass: "control", Idempotent: true,
		Description: "Maintain a public checklist for the authorized goal only. First call: null task, both revisions 0. Insert with step {step_id,title,status} and after_step_id (null for first). Include a reason for structural changes. No private text or unverified completion."}}
}

// PostgreSQL jsonb canonicalizes keys. Reject duplicates before losing them.
func uniquePlanJSON(d *json.Decoder, depth int) bool {
	if depth > 9 {
		return false
	}
	tok, e := d.Token()
	if e != nil {
		return false
	}
	switch tok {
	case json.Delim('{'), json.Delim('['):
		keys := map[string]bool{}
		for d.More() {
			if tok == json.Delim('{') {
				v, err := d.Token()
				k, ok := v.(string)
				if err != nil || !ok || keys[k] {
					return false
				}
				keys[k] = true
			}
			if !uniquePlanJSON(d, depth+1) {
				return false
			}
		}
		_, e = d.Token()
	}
	return e == nil
}
func (a *AgentState) updatePlan(ctx context.Context, end ModelEnd) error {
	s, c := a.store, end.Call
	reject := func(reason string) error {
		status := "KnownFailure"
		if reason == "task_scope_denied" || reason == "plan_disclosure_denied" {
			status = "Denied"
		}
		body, err := json.Marshal(ToolOutcome{Status: status, Code: reason})
		if err != nil {
			return err
		}
		return errors.Join(errors.New(reason), s.record(fact{Kind: "tool_result", Request: end.RequestID, Call: c.ID,
			Message: &Message{Role: "tool", ToolCallID: c.ID, Content: string(body)}}))
	}
	if c.Name != "UpdateTaskPlan" || a.tool.spec != registerPlan().spec || a.dm == nil || !a.dm.Planning || a.dm.host == nil || a.dm.host.startMultiply == nil {
		return reject("task_scope_denied")
	}
	var cmd planCommand
	d := json.NewDecoder(strings.NewReader(c.Arguments))
	if !uniquePlanJSON(d, 0) || json.Unmarshal([]byte(c.Arguments), &cmd) != nil {
		return reject("invalid_plan_operations")
	}
	if _, e := d.Token(); e != io.EOF {
		return reject("invalid_plan_operations")
	}
	if cmd.Schema != 1 {
		return reject("unsupported_plan_schema")
	}
	if len(cmd.Operations) == 0 {
		return reject("invalid_plan_operations")
	}
	if len(cmd.Operations) > 128 || len(c.Arguments) > 65536 {
		return reject("plan_capacity_exceeded")
	}
	var receipt struct {
		Applied      bool
		Task         string `json:"task_id"`
		TaskRevision int64  `json:"task_revision"`
		PlanRevision int64  `json:"plan_revision"`
		Event        int64  `json:"visible_event_ref"`
		Replayed     bool
	}
	s.mu.Lock()
	e := s.pool.QueryRow(ctx, "select run.update_plan($1,$2,$3,$4,$5,$6)", s.run, s.worker, s.generation, end.RequestID, c.ID, json.RawMessage(c.Arguments)).Scan(&receipt)
	if e == nil && !receipt.Replayed {
		s.revision++
	}
	s.mu.Unlock()
	if e != nil {
		var pg *pgconn.PgError
		if errors.As(e, &pg) {
			reason := map[string]string{
				"HP001": "task_revision_conflict",
				"HP002": "plan_revision_conflict",
				"HP003": "completion_evidence_required",
				"HP004": "invalid_progress_count",
				"HP005": "plan_capacity_exceeded",
				"HP006": "input_pending",
				"HP007": "step_id_conflict",
				"HP008": "unknown_step",
				"HP009": "plan_disclosure_denied",
				"HP010": "scope_cancelled",
				"HP011": "task_paused",
				"HP012": "task_terminal",
				"23514": "invalid_plan_operations",
				"42501": "task_scope_denied",
				"HS001": "operation_key_conflict",
			}[pg.Code]
			if reason != "" {
				return reject(reason)
			}
		}
		return dbFailure("update_plan", e)
	}
	if receipt.Task == "" || receipt.TaskRevision < 1 || receipt.PlanRevision < 1 || receipt.Applied != (receipt.Event > 0) {
		return errors.New("invalid_plan_receipt")
	}
	return nil
}
