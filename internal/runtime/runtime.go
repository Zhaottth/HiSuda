package runtime

import (
	"context"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"time"
)

func optional(s string) any {
	if s == "" {
		return nil
	}
	return s
}

func (s *historyStore) admit(ctx context.Context, ev, pending string) error {
	var claim int64
	if ev != "" {
		var err error
		claim, err = s.claim(ctx, ev)
		if err != nil {
			return err
		}
	}
	var rid, root string
	var generation int64
	err := s.pool.QueryRow(ctx, "select * from run.admit_checked($1,$2,$3,$4,$5,$6,$7,$8)", optional(ev), s.worker, claim, s.revision, optional(s.run), s.generation, optional(pending), s.policy.Capacity).Scan(&rid, &root, &generation, &s.revision)
	if err != nil {
		return dbFailure("admit", err)
	}
	if s.run == "" {
		s.run, s.root, s.generation = rid, root, generation
		s.control.Lock()
		s.active = rid
		s.control.Unlock()
		if s.started != nil {
			s.started(root, rid)
		}
	}
	return nil
}
func (s *historyStore) step(action string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_, e := s.pool.Exec(ctx, "select run.step_lease($1,$2,$3,$4)", s.run, s.worker, s.generation, action)
	if e != nil {
		return dbFailure("lease", e)
	}
	return nil
}
func (s *historyStore) end(action string) error {
	if s == nil {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.run == "" {
		return nil
	}
	err := s.step(action)
	s.run = ""
	s.control.Lock()
	s.active = ""
	s.control.Unlock()
	if err != nil {
		s.failed = true
	}
	return err
}
func (s *historyStore) watch(scope *CancellationScope) func() {
	ctx, cancel := context.WithCancel(context.Background())
	listener := make(chan struct{})
	go func() { defer close(listener); s.listen(ctx, scope, s.run, s.generation) }()
	done := make(chan struct{})
	stopped := make(chan struct{})
	go func() {
		defer close(stopped)
		tick := time.NewTicker(4 * time.Second)
		defer tick.Stop()
		for {
			select {
			case <-done:
				return
			case <-tick.C:
				s.mu.Lock()
				err := s.step("renew")
				if err != nil {
					s.failed = true
				}
				s.mu.Unlock()
				if err != nil {
					scope.Cancel(TerminationRevoked)
					return
				}
			}
		}
	}()
	return func() { cancel(); close(done); <-stopped; <-listener }
}
func (a *AgentState) recoverInput(ctx context.Context) error {
	s := a.store
	if s == nil {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if a.needsResume {
		if s.policy.Capacity == 0 {
			return errors.New("queued: execution_capacity")
		}
		return s.admit(ctx, "", a.Watermarks().PendingIDs[0])
	}
	var data []byte
	if err := s.pool.QueryRow(ctx, "select run.next_input()").Scan(&data); err != nil {
		return dbFailure("next", err)
	}
	if data == nil {
		return nil
	}
	var next struct {
		ID   string
		Body fact
	}
	if json.Unmarshal(data, &next) != nil || next.Body.Message == nil {
		return errors.New("invalid_event")
	}
	if err := s.admit(ctx, next.ID, ""); err != nil {
		return err
	}
	a.steering.store = nil
	defer func() { a.steering.store = s }()
	if _, _, err := a.steering.enqueue(next.Body.Input, next.Body.Message.Content, next.Body.Mode); err != nil {
		return err
	}
	a.needsResume = true
	return nil
}

var errModelQueue = errors.New("queued: model_capacity")

type attempt struct {
	op              string
	rev, generation int64
}

func (s *historyStore) prepare(ctx context.Context, id, call string, args map[string]any) (attempt, error) {
	var x attempt
	if s == nil {
		return x, nil
	}
	kind := "model"
	if call != "" {
		kind = "tool"
	}
	x.op = kind + "/" + id + "/" + call
	args["schema_version"] = 1
	if err := s.pool.QueryRow(ctx, "select run.prepare_effect($1,$2,$3,$4,$5,$6,$7)", s.run, s.worker, s.generation, x.op, id, optional(call), args).Scan(&x.rev); err != nil {
		return x, dbFailure("prepare", err)
	}
	return x, nil
}

// Journal dispatch with request adoption, and completion with the protocol
// fact. A failed commit never grants permission to send or to send again.
func (s *historyStore) transition(ctx context.Context, x *attempt, state string, proof map[string]any, f *fact) error {
	if s == nil {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.failed {
		return errors.New("history_reload_required")
	}
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return dbFailure("effect", err)
	}
	defer tx.Rollback(context.Background())
	if state == "dispatching" {
		err = tx.QueryRow(ctx, "select run.begin_attempt($1,$2,$3,$4,$5,$6)", s.run, s.worker, s.generation, x.op, x.rev, s.policy).Scan(&x.generation)
		if err == nil && x.generation == 0 {
			return errModelQueue
		}
	} else {
		proof["schema_version"] = 1
		_, err = tx.Exec(ctx, "select run.observe_effect($1,$2,$3,$4,$5,$6,$7,$8)", s.run, s.worker, s.generation, x.op, x.generation, x.rev+1, state, proof)
	}
	if err != nil {
		return dbFailure("effect", err)
	}
	head := s.revision
	if f != nil {
		if err = tx.QueryRow(ctx, "select run.append_history($1,$2,$3,$4,$5,$6)", s.run, s.worker, s.generation, head, f.key(), f).Scan(&head); err != nil {
			return dbFailure("effect_fact", err)
		}
	}
	if err = tx.Commit(ctx); err != nil {
		s.failed = true
		return dbFailure("effect_commit", err)
	}
	s.revision = head
	return nil
}
func (s *historyStore) receipt(x *attempt, state string, proof map[string]any, f *fact) error {
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	err := s.transition(ctx, x, state, proof, f)
	if err != nil && s != nil {
		_, _ = s.pool.Exec(ctx, "select run.late_fact($1,$2,$3,$4,$5)", x.op, x.generation, s.run, s.worker, proof)
	}
	return err
}
func (s *historyStore) startModel(ctx context.Context, req *ModelRequest) (attempt, error) {
	var x attempt
	if s == nil {
		return x, nil
	}
	spec := req.spec
	spec.RunID = ""
	var data []byte
	err := s.pool.QueryRow(ctx, "select run.prepared_model($1,$2,$3)", s.run, s.worker, s.generation).Scan(&data)
	if err != nil {
		return x, dbFailure("original_effect", err)
	}
	if data != nil {
		var prev ModelSpec
		if json.Unmarshal(data, &prev) != nil || prev.Account != spec.Account || prev.RootID != spec.RootID || prev.ModelConfigVersion != spec.ModelConfigVersion || prev.ModelRef != spec.ModelRef ||
			!slices.Equal(prev.InputIDs, spec.InputIDs) || !slices.Equal(prev.ToolSpecs, spec.ToolSpecs) || !prev.Deadline.After(time.Now()) || len(prev.Messages) != len(spec.Messages) {
			return x, errors.New("stale_prepared_model")
		}
		for i, m := range prev.Messages {
			cur := spec.Messages[i]
			if i == len(spec.Messages)-1 {
				m.Content, _, _ = strings.Cut(m.Content, tailMarker)
				cur.Content, _, _ = strings.Cut(cur.Content, tailMarker)
			}
			if m != cur {
				return x, errors.New("prepared_context_changed")
			}
		}
		spec = prev
		req.spec = prev
		req.spec.RunID = s.run
	}
	x, err = s.prepare(ctx, spec.RequestID, "", map[string]any{"spec": spec})
	if err != nil {
		return x, err
	}
	err = s.transition(ctx, &x, "dispatching", nil, &fact{Kind: "control", Request: spec.RequestID, State: "request_started", Inputs: spec.InputIDs})
	return x, err
}

// A DM never loads the personal Main into the model projection. The committed
// input is the entire permitted source set in this first customer boundary.
type dmManifest struct {
	Act      bool
	Prompt   string
	frames   bool
	Body     string
	Read     string `json:"read_scope"`
	Audience string `json:"audience_scope"`
	Release  string `json:"release_manifest"`
	Source   struct {
		ID                     string `json:"source"`
		Session, Account, Room string
	} `json:"request_source_manifest"`
}

func (m *dmManifest) project(spec *ModelSpec, history []Entry, tool ToolSpec) error {
	if len(history) != 1 || history[0].InputID != m.Source.ID || history[0].Message != (Message{Role: "user", Content: m.Body}) ||
		spec.Account != m.Source.Account || m.Audience == "" || m.Read == "" || m.Release == "" || tool != registerSendMessage(m.Audience).spec {
		return errors.New("dm_source_mismatch")
	}
	spec.Purpose = "dm.reply"
	spec.OutputMode = "publish_complete"
	spec.ModelConfigVersion += "+responses-send-v1"
	spec.SourceSnapshotRef, spec.RequestSourceManifestRef = m.Read, m.Release
	spec.AudienceScopeRef, spec.ReleaseManifestRef = m.Audience, m.Release
	spec.InputIDs = []string{m.Source.ID}
	spec.Messages = []Message{history[0].Message}
	spec.ToolSpecs = []ToolSpec{tool}
	if m.frames {
		if m.Prompt == "" {
			return errors.New("missing_frame_protocol")
		}
		spec.OutputMode = "publish_frames"
		spec.ModelConfigVersion = DevVersion
		spec.ResponseSchema = spec.RequestID
		spec.ToolSpecs = nil
		spec.Messages = []Message{{Role: "system", Content: strings.ReplaceAll(m.Prompt, "STREAM_KEY", spec.RequestID)}, history[0].Message}
	}
	return nil
}

// Maintenance owns exactly one sealed inference. No agent turn, tools, continuation,
// history write, or resubmission is permitted for an editor suggestion.
func (d *DMs) Predict(ctx context.Context) error {
	worker := newID()
	req, err := d.takePrediction(ctx, worker)
	if err != nil || req == nil {
		return err
	}
	spec := req.spec
	scope, stop := context.WithDeadline(ctx, spec.Deadline)
	defer stop()
	var answer ModelReply
	reason, question := "revoked", ""
	live, checkErr := d.predictionLive(scope, spec.RunID, worker)
	if live && scope.Err() == nil {
		done := make(chan error, 1)
		go func() {
			tick := time.NewTicker(100 * time.Millisecond)
			defer tick.Stop()
			for {
				select {
				case <-scope.Done():
					done <- nil
					return
				case <-tick.C:
					ok, e := d.predictionLive(scope, spec.RunID, worker)
					if !ok {
						if scope.Err() != nil {
							e = nil
						}
						done <- e
						stop()
						return
					}
				}
			}
		}()
		answer, err = d.model.Complete(scope, req)
		ended := scope.Err()
		stop()
		checkErr = <-done
		switch {
		case errors.Is(ended, context.DeadlineExceeded):
			reason = "timeout"
		case ended != nil:
			reason = "revoked"
		case err != nil:
			reason = "transport"
		case answer.RequestID != spec.RequestID || answer.FinishReason != "stop" || answer.Call != (ToolCall{}):
			reason = "invalid_output"
		case answer.Usage.State != "confirmed" || answer.ProviderRequestID == "" ||
			answer.Usage.Input < 1 || answer.Usage.Input > 2048 || answer.Usage.Output < 1 ||
			answer.Usage.Output > spec.OutputLimit || answer.Usage.CachedInput < 0 || answer.Usage.CachedInput > answer.Usage.Input:
			reason = "unknown_usage"
		default:
			question, reason = predictionText(answer.Text)
		}
	}
	if answer.RequestID != spec.RequestID || answer.Usage.State == "" {
		answer.Usage = Usage{State: "unknown"}
	}
	proof := map[string]any{"schema_version": 1, "provider": answer.ProviderRequestID, "request": spec.RequestID,
		"usage": answer.Usage, "reason": reason}
	return errors.Join(checkErr, d.finishPrediction(spec.RunID, worker, proof, question, reason))
}
