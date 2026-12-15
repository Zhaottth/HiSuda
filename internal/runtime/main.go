package runtime

import (
	"bufio"
	"context"
	"fmt"
	"io"

	"time"
)

// Chat reads one line by default. Charging for further lines requires explicit
// session mode. Keep interrupt handling scoped to active work, not idle stdin.
func Chat(in io.Reader, out, errOut io.Writer, model ModelInterface, stream, session bool) int {
	return ChatWithContext(context.Background(), in, out, errOut, model, stream, session)
}

// ChatWithContext drives the minimal CLI loop with an explicit cancellation
// context. Cancellation terminates the loop without starting queued lines.
func ChatWithContext(parent context.Context, in io.Reader, out, errOut io.Writer, model ModelInterface, stream, session bool) int {
	return ChatSession(parent, in, out, errOut, model, stream, session, nil, "", false)
}

func ChatSession(parent context.Context, in io.Reader, out, errOut io.Writer, model ModelInterface, stream, session bool, d *Database, key string, resume bool) int {
	if parent == nil {
		parent = context.Background()
	}
	var agent *AgentState
	if d == nil {
		agent = NewAgent(model)
	} else {
		var err error
		agent, err = openAgent(parent, d, model)
		if err != nil {
			fmt.Fprintln(errOut, err)
			return 1
		}
		defer agent.store.close()
		agent.inputKey = key
		agent.store.started = func(root, run string) { fmt.Fprintf(errOut, "root_id=%s run_id=%s\n", root, run) }
	}
	var lastItem string
	var emit func(ModelDelta) error
	if stream {
		emit = func(d ModelDelta) error {
			if lastItem != "" && d.ItemID != lastItem {
				if _, err := io.WriteString(out, "\n"); err != nil {
					return err
				}
			}
			lastItem = d.ItemID
			_, err := io.WriteString(out, d.Text)
			return err
		}
	}
	scan := bufio.NewScanner(in)
	scan.Buffer(make([]byte, MaxInputBytes+2), MaxInputBytes+2)
	read := false
	for resume || scan.Scan() {
		// ScanLines can return a partial final token on a non-EOF read error.
		if scan.Err() != nil {
			break
		}
		if err := parent.Err(); err != nil {
			fmt.Fprintln(errOut, err)
			return 1
		}
		read = true
		lastItem = ""
		ctx, cancel := agent.store.interrupt(parent, d)
		var ends []ModelEnd
		var err error
		if resume {
			ends, err = agent.resume(ctx, emit)
		} else {
			ends, err = agent.RunAgent(ctx, scan.Text(), TurnContext{}, emit)
		}
		// Capacity waits own no Run or writer. A timeout leaves the original
		// prepared request available for explicit recovery.
		for wake := 0; err == errModelQueue && wake < 3 && ctx.Err() == nil; wake++ {
			waitReady(ctx, agent.store.pool)
			ends, err = agent.resume(ctx, emit)
		}
		cancel()
		if err == errInputReplay {
			fmt.Fprintln(errOut, errInputReplay, key)
			return 0
		}
		for _, end := range ends {
			if stream {
				fmt.Fprintf(errOut, "state=%s fragments=%d reads=%d first=%s last=%s ", end.State, end.Fragments, end.TextReads, end.First.Format(time.RFC3339Nano), end.Last.Format(time.RFC3339Nano))
			} else if end.State != "" && end.State != "completed" {
				fmt.Fprintf(errOut, "state=%s ", end.State)
			}
			if end.Termination != TerminationNone {
				fmt.Fprintf(errOut, "termination=%s ", end.Termination)
			}
			fmt.Fprintf(errOut, "request_id=%s provider_request_id=%s completion_id=%s model=%s finish=%s usage=%s",
				end.RequestID, end.ProviderRequestID, end.CompletionID, end.Model, end.FinishReason, end.Usage.State)
			if end.Usage.State == "confirmed" {
				fmt.Fprintf(errOut, " input=%d output=%d", end.Usage.Input, end.Usage.Output)
			}
			fmt.Fprintln(errOut)
		}
		if err != nil {
			if stream && len(ends) > 0 && ends[len(ends)-1].Fragments > 0 {
				fmt.Fprintln(out)
			}
			fmt.Fprintln(errOut, err)
			if len(ends) == 0 && TerminationReasonOf(err) == TerminationNone {
				return 2
			}
			return 1
		}
		if stream {
			if _, err := fmt.Fprintln(out); err != nil {
				fmt.Fprintln(errOut, "sink_error")
				return 1
			}
		} else {
			for _, end := range ends {
				if end.State == "completed" && end.FinishReason == "stop" {
					if _, err := fmt.Fprintln(out, end.Text); err != nil {
						fmt.Fprintln(errOut, "sink_error")
						return 1
					}
				}
			}
		}
		if !session || resume {
			return 0
		}
	}
	if !read || scan.Err() != nil {
		fmt.Fprintln(errOut, "invalid_input")
		return 2
	}
	return 0
}
