package main

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"os"
	"os/signal"
	"strings"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
)

const usage = "Usage: hisuda --help | --version | chat --config PATH [--stream]"

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}

func run(args []string, out, errOut io.Writer) int {
	stream := len(args) == 4 && args[3] == "--stream"
	if (len(args) == 3 || stream) && args[0] == "chat" && args[1] == "--config" {
		if err := runtime.ReadDevConfig(args[2]); err != nil {
			fmt.Fprintln(errOut, err)
			return 2
		}
		return chat(os.Stdin, out, errOut, providers.OpenAI{}, stream)
	}
	if len(args) == 1 {
		switch args[0] {
		case "--help", "-h":
			fmt.Fprintln(out, usage)
			return 0
		case "--version":
			fmt.Fprintln(out, "hisuda v2 (development)")
			return 0
		}
	}
	fmt.Fprintln(errOut, "missing or invalid arguments")
	fmt.Fprintln(errOut, usage)
	return 2
}

func chat(in io.Reader, out, errOut io.Writer, model runtime.ModelInterface, stream bool) int {
	line, err := bufio.NewReader(io.LimitReader(in, runtime.MaxInputBytes+3)).ReadString('\n')
	if err != nil && err != io.EOF {
		fmt.Fprintln(errOut, "invalid_input")
		return 2
	}
	req, err := runtime.NewDevRequest(strings.TrimSuffix(strings.TrimSuffix(line, "\n"), "\r"))
	if err != nil {
		fmt.Fprintln(errOut, err)
		return 2
	}
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt)
	defer cancel()
	var r runtime.ModelReply
	if stream {
		var end runtime.ModelEnd
		end, err = model.Stream(ctx, req, func(d runtime.ModelDelta) error {
			_, e := io.WriteString(out, d.Text)
			return e
		})
		r = end.ModelReply
		if end.Fragments > 0 {
			fmt.Fprintln(out)
		}
		fmt.Fprintf(errOut, "state=%s fragments=%d reads=%d first=%s last=%s ", end.State, end.Fragments, end.TextReads, end.First.Format(time.RFC3339Nano), end.Last.Format(time.RFC3339Nano))
	} else {
		r, err = model.Complete(ctx, req)
	}
	fmt.Fprintf(errOut, "request_id=%s provider_request_id=%s completion_id=%s model=%s finish=%s usage=%s",
		r.RequestID, r.ProviderRequestID, r.CompletionID, r.Model, r.FinishReason, r.Usage.State)
	if r.Usage.State == "confirmed" {
		fmt.Fprintf(errOut, " input=%d output=%d", r.Usage.Input, r.Usage.Output)
	}
	fmt.Fprintln(errOut)
	if err != nil {
		fmt.Fprintln(errOut, err)
		return 1
	}
	if !stream {
		fmt.Fprintln(out, r.Text)
	}
	return 0
}
