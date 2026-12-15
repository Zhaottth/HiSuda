package runtime

import (
	"context"
	"encoding/json"
	"errors"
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
		if err := s.pool.QueryRow(ctx, "select run.claim_input($1,$2)", ev, s.worker).Scan(&claim); err != nil {
			return dbFailure("claim", err)
		}
	}
	var rid, root string
	var generation int64
	err := s.pool.QueryRow(ctx, "select * from run.admit($1,$2,$3,$4,$5,$6,$7)", optional(ev), s.worker, claim, s.revision, optional(s.run), s.generation, optional(pending)).Scan(&rid, &root, &generation, &s.revision)
	if err != nil {
		return dbFailure("admit", err)
	}
	if s.run == "" {
		s.run, s.root, s.generation = rid, root, generation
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
	if err != nil {
		s.failed = true
	}
	return err
}
func (s *historyStore) watch(scope *CancellationScope) func() {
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
	return func() { close(done); <-stopped }
}
func (a *AgentState) recoverInput(ctx context.Context) error {
	s := a.store
	if s == nil {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if a.needsResume {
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
