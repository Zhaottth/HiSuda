package main

import (
	"fmt"
	"io"
	"os"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
)

const usage = "Usage: hisuda --help | --version | chat --config PATH [--stream] [--session]"

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}

func run(args []string, out, errOut io.Writer) int {
	if len(args) >= 3 && args[0] == "chat" && args[1] == "--config" {
		var stream, session bool
		for _, flag := range args[3:] {
			switch {
			case flag == "--stream" && !stream:
				stream = true
			case flag == "--session" && !session:
				session = true
			default:
				fmt.Fprintln(errOut, usage)
				return 2
			}
		}
		if err := runtime.ReadDevConfig(args[2]); err != nil {
			fmt.Fprintln(errOut, err)
			return 2
		}
		return runtime.Chat(os.Stdin, out, errOut, providers.OpenAI{}, stream, session)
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
