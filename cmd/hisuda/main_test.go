package main

import (
	"bytes"
	"strings"
	"testing"
)

func TestT0001(t *testing.T) {
	for _, tc := range []struct {
		name string
		args []string
		code int
		want string
	}{
		{"help", []string{"--help"}, 0, "Usage: hisuda"},
		{"short", []string{"-h"}, 0, "Usage: hisuda"},
		{"version", []string{"--version"}, 0, "hisuda v2"},
		{"empty", nil, 2, "Usage:"},
		{"unknown", []string{"--unknown"}, 2, "Usage:"},
		{"extra", []string{"--version", "extra"}, 2, "Usage:"},
		{"cancelScope", []string{"cancel", "--config", "unused"}, 2, "Usage:"},
		{"badRun", []string{"cancel", "--config", "unused", "--run", "invalid"}, 2, "Usage:"},
		{"twoScopes", []string{"cancel", "--config", "unused", "--run", "one", "--root", "two"}, 2, "Usage:"},
		{"missingConfig", []string{"chat", "--config"}, 2, "Usage:"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var out, stderr bytes.Buffer
			code := run(tc.args, &out, &stderr)
			got, other := out.String(), stderr.String()
			if tc.code != 0 {
				got, other = other, got
			}
			if code != tc.code || !strings.Contains(got, tc.want) || other != "" {
				t.Fatalf("exit %d, stdout %q, stderr %q", code, out.String(), stderr.String())
			}
		})
	}
}
