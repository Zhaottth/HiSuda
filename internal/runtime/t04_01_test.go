package runtime

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"
)

func TestT0401(t *testing.T) {
	a := NewAgent(nil)
	spec := a.tool.spec
	if spec != NewAgent(nil).tool.spec || spec.Version != "1" || spec.Name != "multiply_integers" ||
		!json.Valid([]byte(spec.InputSchema)) || !json.Valid([]byte(spec.OutputSchema)) ||
		spec.SchemaDigest != digest(spec.InputSchema+"\n"+spec.OutputSchema) ||
		spec.SchemaDigest != "c23e3036fe1e48f7f4da14950bca21f595fc7cf42e4e1ca3cb8abad88c9fda58" ||
		spec.SideEffectClass != "pure" || spec.Executor != "runtime" || spec.Timeout != 100*time.Millisecond {
		t.Fatal("unstable tool spec")
	}
	t.Logf("name=%s version=%s schema_digest=%s", spec.Name, spec.Version, spec.SchemaDigest)
	actual := a.tool.handle
	count := 0
	var lastDigest string
	a.tool.handle = func(ctx context.Context, p toolPermit) ToolOutcome {
		count++
		deadline, ok := ctx.Deadline()
		if !ok || time.Until(deadline) > spec.Timeout || p.spec != spec || p.SessionID != a.sessionID ||
			p.ArgsDigest == "" || p.RunID != "run" || p.RequestID != "req" || p.CallID == "" || p.Version != "1" {
			t.Fatal("unbound permit")
		}
		lastDigest = p.ArgsDigest
		return actual(ctx, p)
	}
	id := 0
	invoke := func(ctx context.Context, s ToolSpec, name, raw string) ToolOutcome {
		id++
		return a.executeTool(ctx, "run", "req", s, ToolCall{ID: fmt.Sprint(id), Name: name, Arguments: raw})
	}
	const valid = `{"a":-7,"b":6}`
	t.Run("native", func(t *testing.T) {
		var first string
		for i, tc := range []struct {
			raw  string
			want int64
		}{
			{valid, -42}, {`{ "b":6, "a":-7 }`, -42},
			{`{"a":-1000000,"b":1000000}`, -1_000_000_000_000},
			{`{"a":-1000000,"b":-1000000}`, 1_000_000_000_000},
			{`{"a":0,"b":-31}`, 0},
			{valid + strings.Repeat(" ", 256-len(valid)), -42},
		} {
			got := invoke(t.Context(), spec, spec.Name, tc.raw)
			if got.Status != "Completed" || !got.Executed || got.Data == nil || got.Data.Product != tc.want || got.Code != "" || count != i+1 {
				t.Fatalf("case %d: %+v", i, got)
			}
			if i == 0 {
				first = lastDigest
			}
			if i == 1 && first != lastDigest {
				t.Fatal("order-dependent permit")
			}
		}
	})
	before := count
	t.Run("schema", func(t *testing.T) {
		for _, raw := range []string{
			"", `{`, `{"a":1,"b":2`, `{"a":1}`, `{"A":1,"b":2}`, `{"a":1,"a":2,"b":3}`,
			`{"a":1,"\u0061":2,"b":3}`, `{"a":1,"b":2,"actor":"x"}`, `{"a":true,"b":2}`, `{"a":null,"b":0}`,
			`{"a":1.5,"b":2}`, `{"a":1e1,"b":2}`, `{"a":"1","b":2}`, `{"a":[],"b":2}`, `{"a":{},"b":2}`,
			`{"a":9223372036854775808,"b":0}`, `{"a":-1000001,"b":2}`, `{"a":1,"b":1000001}`,
			`[]`, `null`, valid + "{}", valid + "\xff", valid + strings.Repeat(" ", 257-len(valid)),
		} {
			got := invoke(t.Context(), spec, spec.Name, raw)
			if got.Status != "KnownFailure" || got.Code != "invalid_arguments" || got.Executed || got.Data != nil {
				t.Fatalf("accepted %q", raw)
			}
		}
	})
	t.Run("permit", func(t *testing.T) {
		old, changed := spec, spec
		old.Version = "0"
		changed.SchemaDigest = digest("different")
		for _, got := range []ToolOutcome{
			invoke(t.Context(), old, spec.Name, valid), invoke(t.Context(), changed, spec.Name, valid),
			invoke(t.Context(), spec, "other", valid), a.executeTool(t.Context(), "run", "req", spec, ToolCall{Name: spec.Name, Arguments: valid}),
		} {
			if got.Status != "Denied" || got.Executed || got.Data != nil || got.Code != "tool_not_permitted" {
				t.Fatal("bypassed permit")
			}
		}
		canceled, cancel := context.WithCancel(t.Context())
		cancel()
		past, stop := context.WithDeadline(t.Context(), time.Now().Add(-time.Second))
		defer stop()
		for code, ctx := range map[string]context.Context{"canceled": canceled, "tool_timeout": past} {
			got := invoke(ctx, spec, spec.Name, valid)
			if got.Executed || got.Code != code || got.Status != "KnownFailure" {
				t.Fatalf("stop: %+v", got)
			}
		}
	})
	if count != before {
		t.Fatal("invalid call reached native tool")
	}
	// Include the separate missing-ID case, which cannot use invoke.
	t.Logf("real native executions=%d rejected without dispatch=%d", count, id-count+1)
	t.Run("result", func(t *testing.T) {
		a.tool.handle = func(context.Context, toolPermit) ToolOutcome {
			return ToolOutcome{Status: "Completed", Executed: true, Data: &product{Product: maxProduct + 1}}
		}
		got := invoke(t.Context(), spec, spec.Name, valid)
		if got.Status != "KnownFailure" || got.Code != "invalid_result" || got.Data != nil {
			t.Fatal("unchecked result")
		}
	})
}
