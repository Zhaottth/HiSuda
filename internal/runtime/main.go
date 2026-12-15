package runtime

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"os"
	"os/signal"
	"time"
)

// Chat reads one line by default. Charging for further lines requires explicit
// session mode. Keep interrupt handling scoped to active work, not idle stdin.
func Chat(in io.Reader, out, errOut io.Writer, model ModelInterface, stream, session bool) int {
	agent := NewAgent(model)
	var emit func(ModelDelta) error
	if stream {
		emit = func(d ModelDelta) error {
			_, err := io.WriteString(out, d.Text)
			return err
		}
	}
	scan := bufio.NewScanner(in)
	scan.Buffer(make([]byte, MaxInputBytes+2), MaxInputBytes+2)
	read := false
	for scan.Scan() {
		// ScanLines can return a partial final token on a non-EOF read error.
		if scan.Err() != nil {
			break
		}
		read = true
		ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt)
		ends, err := agent.RunAgent(ctx, scan.Text(), TurnContext{}, emit)
		cancel()
		for _, end := range ends {
			if stream {
				fmt.Fprintf(errOut, "state=%s fragments=%d reads=%d first=%s last=%s ", end.State, end.Fragments, end.TextReads, end.First.Format(time.RFC3339Nano), end.Last.Format(time.RFC3339Nano))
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
			if len(ends) == 0 {
				return 2
			}
			return 1
		}
		answer := ""
		if !stream {
			answer = ends[len(ends)-1].Text
		}
		if _, err := fmt.Fprintln(out, answer); err != nil {
			fmt.Fprintln(errOut, "sink_error")
			return 1
		}
		if !session {
			return 0
		}
	}
	if !read || scan.Err() != nil {
		fmt.Fprintln(errOut, "invalid_input")
		return 2
	}
	return 0
}
