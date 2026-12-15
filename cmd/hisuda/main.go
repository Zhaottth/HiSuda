package main

import (
	"fmt"
	"io"
	"os"
)

const usage = "Usage: hisuda --help | --version"

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}

func run(args []string, out, errOut io.Writer) int {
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
