package main

import (
	"context"
	"fmt"
	"github.com/Zhaottth/HiSuda/internal/host"
	"github.com/Zhaottth/HiSuda/internal/server"
	"io"
	"os"
	"os/signal"
	"regexp"
	"strings"
	"syscall"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
	"github.com/Zhaottth/HiSuda/migrations"
)

const usage = "Usage: hisuda --help | --version | reconcile --config PATH --request ID | serve --config PATH [--check-host] | host --config PATH | cancel --config PATH (--root ID | --run ID) | migrate --config PATH | chat --config PATH [--sdk] [--stream] [--session | --input-id=ID | --resume]"

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}

func run(args []string, out, errOut io.Writer) int {
	if len(args) == 5 && args[0] == "reconcile" && args[1] == "--config" && args[3] == "--request" && regexp.MustCompile("^[a-f0-9]{32}$").MatchString(args[4]) {
		cfg, err := runtime.ReadDevConfig(args[2])
		if err != nil || cfg.Database == nil {
			fmt.Fprintln(errOut, "database_config_required")
			return 2
		}
		state, err := server.Reconcile(context.Background(), cfg.Database, args[4])
		if err != nil {
			fmt.Fprintln(errOut, err)
			return 1
		}
		fmt.Fprintln(out, state)
		return 0
	}
	if len(args) == 4 && args[0] == "serve" && args[1] == "--config" && args[3] == "--check-host" {
		if err := server.CheckHost(context.Background(), args[2]); err != nil {
			fmt.Fprintln(errOut, err)
			return 1
		}
		fmt.Fprintln(out, "cube_health_ok")
		return 0
	}
	if len(args) == 5 && args[0] == "guest" && args[1] == "--listen" && args[3] == "--workspace" {
		ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
		defer stop()
		if err := host.ServeGuest(ctx, args[2], args[4]); err != nil {
			fmt.Fprintln(errOut, err)
			return 1
		}
		return 0
	}
	if len(args) == 3 && args[0] == "host" && args[1] == "--config" {
		ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
		defer stop()
		if err := host.Serve(ctx, args[2], out); err != nil {
			fmt.Fprintln(errOut, err)
			return 1
		}
		return 0
	}
	if len(args) == 3 && args[0] == "serve" && args[1] == "--config" {
		cfg, err := runtime.ReadDevConfig(args[2])
		if err != nil {
			fmt.Fprintln(errOut, err)
			return 2
		}
		ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
		defer stop()
		if err = server.Serve(ctx, cfg, providers.OpenAI{}, out); err != nil {
			fmt.Fprintln(errOut, err)
			return 1
		}
		return 0
	}
	if len(args) == 5 && args[0] == "cancel" && args[1] == "--config" && (args[3] == "--root" || args[3] == "--run") && regexp.MustCompile("^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}$").MatchString(args[4]) {
		cfg, err := runtime.ReadDevConfig(args[2])
		if err != nil || cfg.Database == nil {
			fmt.Fprintln(errOut, "database_config_required")
			return 2
		}
		result, err := runtime.StopWork(context.Background(), cfg.Database, args[4], args[3] == "--root")
		if err != nil {
			fmt.Fprintln(errOut, err)
			return 1
		}
		fmt.Fprintln(out, result)
		return 0
	}
	if len(args) == 3 && args[0] == "migrate" && args[1] == "--config" {
		cfg, err := runtime.ReadDevConfig(args[2])
		if err != nil {
			fmt.Fprintln(errOut, err)
			return 2
		}
		conn, err := cfg.Database.Connection("hisuda_migrator")
		if err != nil {
			fmt.Fprintln(errOut, err)
			return 2
		}
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		count, err := migrations.Up(ctx, conn)
		if err != nil {
			fmt.Fprintln(errOut, "migration_failed", migrations.Reason(err))
			return 1
		}
		fmt.Fprintf(out, "hisuda_test applied=%d\n", count)
		return 0
	}
	if len(args) >= 3 && args[0] == "chat" && args[1] == "--config" {
		var stream, session, resume, sdk bool
		var key string
		for _, flag := range args[3:] {
			switch {
			case flag == "--sdk" && !sdk:
				sdk = true
			case flag == "--stream" && !stream:
				stream = true
			case flag == "--resume" && !resume && !session && key == "":
				resume = true
			case !resume && strings.HasPrefix(flag, "--input-id=") && key == "" && !session && regexp.MustCompile(`^[A-Za-z0-9._-]{1,128}$`).MatchString(strings.TrimPrefix(flag, "--input-id=")):
				key = strings.TrimPrefix(flag, "--input-id=")
			case !resume && flag == "--session" && !session && key == "":
				session = true
			default:
				fmt.Fprintln(errOut, usage)
				return 2
			}
		}
		cfg, err := runtime.ReadDevConfig(args[2])
		if err != nil {
			fmt.Fprintln(errOut, err)
			return 2
		}
		if (sdk || resume || key != "") && cfg.Database == nil {
			fmt.Fprintln(errOut, "database_config_required")
			return 2
		}
		var model runtime.ModelInterface = providers.OpenAI{}
		if sdk {
			model = providers.OpenAISDK{Chat: providers.DevSDKProfile()}
		}
		return runtime.ChatSession(context.Background(), os.Stdin, out, errOut, model, stream, session, cfg.Database, key, resume)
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
