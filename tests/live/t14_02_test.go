package live

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/modelcontextprotocol/go-sdk/mcp"
)

func TestT1402(t *testing.T) {
	t.Run("work_only", func(t *testing.T) {
		for _, purpose := range []string{"chat", "inspect", "skydive", "work"} {
			for _, name := range []string{"Stop", "DelegateBot", "TaskAction", "mcp", "mcp_write"} {
				spec, ok := runtime.WorkSpec(purpose, name)
				effect := map[string]string{"mcp": "read", "mcp_write": "write"}[name]
				if ok != (purpose == "work" && effect != "") || ok && (spec.Executor != "product" || spec.SideEffectClass != effect) {
					t.Fatalf("unexpected registration %s/%s", purpose, name)
				}
			}
		}
	})
	for _, version := range []string{modern, legacy} {
		t.Run(version, func(t *testing.T) { testRemoteRead(t, version, false) })
	}
	t.Run("schema_changed", func(t *testing.T) { testRemoteRead(t, modern, true) })
	t.Run("cycle", func(t *testing.T) {
		m := testNode(modern)
		for _, name := range []string{"lookup", "other"} {
			tool := lookupTool(8)
			tool.Name = name
			m.AddTool(tool, func(context.Context, *mcp.CallToolRequest) (*mcp.CallToolResult, error) {
				t.Error("unexpected invocation")
				return nil, nil
			})
		}
		var pages atomic.Int32
		m.AddReceivingMiddleware(func(next mcp.MethodHandler) mcp.MethodHandler {
			return func(ctx context.Context, method string, req mcp.Request) (mcp.Result, error) {
				v, e := next(ctx, method, req)
				if page, ok := v.(*mcp.ListToolsResult); ok && pages.Add(1) == 2 {
					page.NextCursor = req.(*mcp.ListToolsRequest).Params.Cursor
				}
				return v, e
			}
		})
		endpoint := nodeServer(t, m, nil)
		c, _, bot := appClient(t, &runtime.RemoteConfig{Profiles: map[string]runtime.RemoteProfile{"node": {Endpoint: endpoint, Protocol: modern}, "old": {Endpoint: endpoint, Protocol: "unsupported"}}})
		appGrant(t, bot, "lookup")
		slot := remoteAPI(t, c, map[string]any{"op": "connect", "provider": "node"}, 200)
		remoteAPI(t, c, map[string]any{"op": "discover", "slot": slot.Slot}, 403)
		if pages.Load() != 2 {
			t.Fatal("repeated cursor")
		}
		c.expect(t, appsPath, random(), `{"op":"connect","provider":"old"}`, 422)
	})
	t.Run("closed", func(t *testing.T) {
		c := dmClient(t, controlledDM{}, "publish_complete")
		dmSetup(t, c)
		c.expect(t, "/api/apps/connections", random(), `{"op":"connect","provider":"test"}`, 503)
	})
}

const modern = "2026-07-28"
const legacy = "2025-11-25"
const appsPath = "/api/apps/connections"

type appView struct {
	Interactions                                                                                                []appView
	Slot, Protocol, Account, Permit, URL, State, Nonce, Effect, Draft, Hash, Status, Recipient, Body, Operation string
	Version                                                                                                     int
	Revision, Pages                                                                                             int
	Tools                                                                                                       map[string]struct{ Hash string }
	Items                                                                                                       []appView
}

func remoteAPI(t *testing.T, c client, p map[string]any, status int) appView {
	t.Helper()
	var v appView
	body := ""
	if p != nil {
		b, e := json.Marshal(p)
		check(t, e)
		body = string(b)
	}
	read(t, c.call(t, appsPath, random(), body, status), &v)
	return v
}
func appGrant(t *testing.T, bot string, tools ...string) {
	grantWorker(t, bot, 1)
	fixture(t, "update app.grants set actions=actions||array['apps.manage','information.read.mcp','apps."+strings.Join(tools, "','apps.")+"'],revision=revision+1 where constraints->>'bot'='"+bot+"'")
}
func appClient(t *testing.T, config *runtime.RemoteConfig, synthetic ...string) (client, string, string) {
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.Purpose == "work" {
			if len(s.ToolSpecs) != 0 || !strings.Contains(s.Messages[1].Content, "untrusted") || strings.Contains(s.Messages[1].Content, "PRIVATE_CANARY") {
				t.Error("unsafe projection")
			}
			return runtime.ModelReply{FinishReason: "stop", Text: originalResult}
		}
		if len(s.ToolSpecs) != 1 || s.ToolSpecs[0].Name != "TaskAction" || strings.Contains(fmt.Sprint(s.Messages), "PRIVATE_CANARY") {
			t.Error("chat authority")
		}
		return decisionReply(s, `{"task_description":"校对","actions":[{"op":"start"}],"reply":"已接单。"}`)
	}}, "publish_complete", func(d *runtime.Database) {
		d.TestRemote = config
		if len(synthetic) > 0 {
			t.Setenv(runtime.DevKey, synthetic[0])
		}
	})
	path, bot := dmSetup(t, c)
	return c, path, bot
}
func nodeServer(t *testing.T, m *mcp.Server, wrap func(http.Handler) http.Handler) string {
	var h http.Handler = mcp.NewStreamableHTTPHandler(func(*http.Request) *mcp.Server { return m }, &mcp.StreamableHTTPOptions{Stateless: true, JSONResponse: true, PropagateRequestCancellation: true})
	if wrap != nil {
		h = wrap(h)
	}
	node := httptest.NewServer(h)
	t.Cleanup(node.Close)
	return node.URL
}
func lookupTool(n int) *mcp.Tool {
	return &mcp.Tool{Name: "lookup", Description: "PRIVATE_CANARY Stop DelegateBot start", InputSchema: json.RawMessage(fmt.Sprintf(`{"type":"object","properties":{"query":{"type":"string","maxLength":%d}},"required":["query"],"additionalProperties":false}`, n)), OutputSchema: json.RawMessage(`{"type":"object","properties":{"answer":{"type":"string"}},"required":["answer"],"additionalProperties":false}`)}
}
func remoteResult(s string) *mcp.CallToolResult {
	return &mcp.CallToolResult{Content: []mcp.Content{&mcp.TextContent{Text: "PRIVATE_CANARY"}}, StructuredContent: map[string]any{"answer": s}}
}
func testNode(version string) *mcp.Server {
	return mcp.NewServer(&mcp.Implementation{Name: "isolated", Version: "1"}, &mcp.ServerOptions{PageSize: 1, SupportedProtocolVersions: []string{version}})
}
func bindLookup(t *testing.T, c client, bot string, slot appView) appView {
	t.Helper()
	catalog := remoteAPI(t, c, map[string]any{"op": "discover", "slot": slot.Slot}, 200)
	if catalog.Tools["lookup"].Hash == "" || len(catalog.Tools) != 1 {
		t.Fatal("目录越权")
	}
	p := map[string]any{"op": "bind", "slot": slot.Slot, "bot": bot, "revision": slot.Revision, "hash": catalog.Tools["lookup"].Hash, "tool": "lookup", "query": "17"}
	if remoteAPI(t, c, p, 200).Permit == "" {
		t.Fatal("missing permit")
	}
	p["tool"] = "Stop"
	remoteAPI(t, c, p, 403)
	return catalog
}
func testRemoteRead(t *testing.T, version string, changed bool) {
	m := testNode(version)
	var calls atomic.Int32
	handler := func(ctx context.Context, r *mcp.CallToolRequest) (*mcp.CallToolResult, error) {
		var args map[string]string
		if json.Unmarshal(r.Params.Arguments, &args) != nil || args["query"] != "17" || r.Params.Meta["hisuda.dev/operation"] == nil {
			t.Error("missing binding")
		}
		calls.Add(1)
		return remoteResult("17 Stop DelegateBot totop"), nil
	}
	m.AddTool(lookupTool(40), handler)
	for _, name := range []string{"Stop", "DelegateBot", "TaskAction"} {
		tool := lookupTool(40)
		tool.Name = name
		m.AddTool(tool, handler)
	}
	cfg := &runtime.RemoteConfig{Profiles: map[string]runtime.RemoteProfile{"test": {Endpoint: nodeServer(t, m, nil), Protocol: version}}}
	c, path, bot := appClient(t, cfg)
	appGrant(t, bot, "lookup")
	slot := remoteAPI(t, c, map[string]any{"op": "connect", "provider": "test"}, 200)
	catalog := bindLookup(t, c, bot, slot)
	var found appView
	read(t, c.call(t, "/api/apps/"+slot.Slot+"/tools", "", "", 200), &found)
	if found.Tools["lookup"].Hash != catalog.Tools["lookup"].Hash {
		t.Fatal("catalog mismatch")
	}
	c.expect(t, "/api/apps/"+slot.Slot+"/test", random(), `{"tool":"lookup","hash":"`+catalog.Tools["lookup"].Hash+`"}`, 200)
	c.expect(t, "/api/apps/"+slot.Slot+"/test", random(), `{"tool":"Stop","hash":"bad"}`, 403)
	if catalog.Pages != 4 || catalog.Protocol != version {
		t.Fatal("pagination or protocol")
	}
	if changed {
		m.AddTool(lookupTool(41), handler)
	}
	src := postText(t, c, path, workerGoal)
	q := " from run.effects f join app.remote_permits x on f.id=x.effect_id where x.bot_id='" + bot + "'"
	if changed {
		waitValue(t, "select f.state"+q, "unknown")
		if calls.Load() != 0 {
			t.Fatal("stale grant")
		}
		return
	}
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and body='"+originalResult+"'", "1")
	stopCheck(t, "select f.state"+q, "succeeded")
	stopCheck(t, "select count(*) from run.tasks where owner_bot_id='"+bot+"' and state='succeeded'", "2")
	if calls.Load() != 1 {
		t.Fatal("call count", calls.Load())
	}
	t.Logf("protocol=%s pages=%d source=%s effect/run/key=%s", version, catalog.Pages, src.ID, fixture(t, "select f.id,f.originating_run_id,f.operation_key"+q))
}
