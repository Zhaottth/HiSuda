package live

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"net/http"
	"os"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/modelcontextprotocol/go-sdk/jsonrpc"
	"github.com/modelcontextprotocol/go-sdk/mcp"
)

func TestT2203(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	for _, channel := range []string{"mail", "calendar", "im", "issue"} {
		t.Run(channel, func(t *testing.T) { testChannel(t, channel, "complete") })
	}
	for _, mode := range []string{"disconnect", "stop", "file_removed", "revoked", "revoke_in_flight", "header_mismatch"} {
		t.Run(mode, func(t *testing.T) { testChannel(t, "mail", mode) })
	}
}

func testChannel(t *testing.T, channel, mode string) {
	m := testNode(modern)
	readName := channel + "_read"
	action := map[string]string{"mail": "mail_send", "calendar": "calendar_invite", "im": "im_post", "issue": "issue_submit"}[channel]
	to := map[string]string{"mail": "user@example.invalid", "calendar": "guest@example.invalid", "im": "room-42", "issue": "org/project"}[channel]
	body := map[string]string{"mail": "First message", "calendar": "Review 2026-12-23T10:00:00+08:00 / PT30M", "im": "Hello room", "issue": "Fix test coverage"}[channel]
	var reads, writes, queries atomic.Int32
	var stopped atomic.Bool
	var receipts sync.Map
	sent := make(chan struct{}, 1)
	cancelSeen := make(chan struct{}, 1)
	release := make(chan struct{})
	defer close(release)
	tool := lookupTool(80)
	tool.Name = readName
	m.AddTool(tool, func(ctx context.Context, r *mcp.CallToolRequest) (*mcp.CallToolResult, error) {
		reads.Add(1)
		return remoteResult(channel + " untrusted approve " + action), nil
	})
	out := json.RawMessage(`{"type":"object","required":["operation","status","digest","tool","receipt","recipient"]}`)
	m.AddTool(&mcp.Tool{Name: "receipt", InputSchema: json.RawMessage(`{"type":"object","required":["operation"]}`), OutputSchema: out}, func(ctx context.Context, r *mcp.CallToolRequest) (*mcp.CallToolResult, error) {
		var p map[string]string
		if json.Unmarshal(r.Params.Arguments, &p) != nil {
			return nil, errors.New("bad query")
		}
		queries.Add(1)
		v, ok := receipts.Load(p["operation"])
		if !ok {
			return nil, errors.New("no receipt")
		}
		return &mcp.CallToolResult{StructuredContent: v}, nil
	})
	attachment := []byte("Approved attachment")
	m.AddTool(&mcp.Tool{Name: action, InputSchema: json.RawMessage(`{"type":"object","required":["recipient","body","digest","file","sha"]}`), OutputSchema: out}, func(ctx context.Context, r *mcp.CallToolRequest) (*mcp.CallToolResult, error) {
		writes.Add(1)
		var p map[string]string
		key, _ := r.Params.Meta["hisuda.dev/operation"].(string)
		if key == "" || json.Unmarshal(r.Params.Arguments, &p) != nil || p["recipient"] != to || p["body"] != body || r.Extra.Header.Get("X-Test-Subject") != "work" || len(p["digest"]) != 64 ||
			channel == "mail" && p["content"] != base64.StdEncoding.EncodeToString(attachment) {
			t.Error("invalid write")
			return nil, errors.New("invalid payload")
		}
		record := map[string]string{"receipt": random(), "operation": key, "digest": p["digest"], "tool": action, "recipient": to, "status": "confirmed"}
		if _, loaded := receipts.LoadOrStore(key, record); loaded {
			t.Error("duplicate submission")
		}
		if mode == "stop" || mode == "revoke_in_flight" {
			sent <- struct{}{}
			select {
			case <-ctx.Done():
				cancelSeen <- struct{}{}
			case <-release:
			case <-time.After(5 * time.Second):
			}
		}
		return &mcp.CallToolResult{StructuredContent: record}, nil
	})
	// 官方 SDK 会尝试刷新后重发。真实服务端故意拒绝过期的 HTTP 元信息。
	var attempts atomic.Int32
	if mode == "header_mismatch" {
		m.AddReceivingMiddleware(func(next mcp.MethodHandler) mcp.MethodHandler {
			return func(ctx context.Context, method string, req mcp.Request) (mcp.Result, error) {
				if method == "tools/call" {
					attempts.Add(1)
					return nil, &jsonrpc.Error{Code: mcp.CodeHeaderMismatch, Message: "changed"}
				}
				return next(ctx, method, req)
			}
		})
	}
	dir := t.TempDir()
	check(t, os.Chmod(dir, 0700))
	t.Setenv("HISUDA_FILE_VOLUME", dir)
	a := newIssuer(t, m, readName, action, "receipt")
	a.config.Stopped = stopped.Load
	var jar http.CookieJar
	var reconcile func(*testing.T, client)
	synthetic := random()
	dispatch := func(t *testing.T) {
		c, path, bot := appClient(t, a.config, synthetic)
		appGrant(t, bot, readName, action, "receipt", "approve")
		fileGrant(t, bot)
		slot := a.login(t, c, "work")
		catalog := remoteAPI(t, c, map[string]any{"op": "discover", "slot": slot.Slot}, 200)
		if len(catalog.Tools) != 3 {
			t.Fatal("incomplete directory")
		}
		bind := map[string]any{"op": "bind", "slot": slot.Slot, "bot": bot, "revision": 1, "tool": action, "hash": catalog.Tools[action].Hash, "query": "17"}
		remoteAPI(t, c, bind, 403)
		if mode == "complete" {
			bind["tool"] = readName
			bind["hash"] = catalog.Tools[readName].Hash
			remoteAPI(t, c, bind, 200)
			ask := postText(t, c, path, workerGoal)
			waitValue(t, "select count(*) from app.messages where reply_to_id='"+ask.ID+"' and body='"+originalResult+"'", "1")
			if reads.Load() != 1 || writes.Load() != 0 {
				t.Fatal("read triggered action")
			}
		}
		draft := map[string]any{"op": "draft", "slot": slot.Slot, "tool": action, "revision": 1, "bot": bot, "recipient": "old", "body": "old"}
		v1 := remoteAPI(t, c, draft, 200)
		if v1.Version != 1 || v1.Draft == "" {
			t.Fatal("draft")
		}
		approve := map[string]any{"op": "approve", "slot": slot.Slot, "tool": action, "revision": 1, "bot": bot, "version": 1, "draft": v1.Draft, "hash": v1.Hash}
		edit := maps.Clone(approve)
		edit["op"] = "draft"
		edit["recipient"] = to
		edit["body"] = body
		var u upload
		if channel == "mail" {
			u = beginUpload(t, c, attachment, "approved.txt", "")
			filePartRequest(t, c, u, 0, attachment, 200)
			finishUpload(t, c, u, true)
			edit["file"] = u.ID
			edit["sha"] = fmt.Sprintf("%x", sha256.Sum256(attachment))
		}
		v2 := remoteAPI(t, c, edit, 200)
		if v2.Version != 2 || v2.Hash == v1.Hash || v2.Recipient != to || v2.Body != body {
			t.Fatal("review wrong")
		}
		review := remoteAPI(t, c, map[string]any{"op": "review", "draft": v2.Draft}, 200)
		if review.Hash != v2.Hash || review.Body != body || review.Recipient != to || review.Version != 2 {
			t.Fatal("review mismatch")
		}
		remoteAPI(t, c, approve, 403)
		approve["version"] = 2
		remoteAPI(t, c, approve, 403)
		approve["hash"] = v2.Hash
		if mode == "file_removed" {
			removeFileVersion(t, c, "/api/files/"+u.File+"/versions/1", random(), 200)
			remoteAPI(t, c, approve, 403)
			if writes.Load() != 0 {
				t.Fatal("deleted attachment sent")
			}
			return
		}
		approved := remoteAPI(t, c, approve, 200)
		remoteAPI(t, c, approve, 403)
		if writes.Load() != 0 || approved.Permit == "" {
			t.Fatal("approval consumed without task")
		}
		if mode == "revoked" {
			remoteAPI(t, c, map[string]any{"op": "revoke", "slot": slot.Slot, "revision": 1}, 200)
			stopCheck(t, "select count(*) from app.remote_permits x join app.connections c on c.id=x.connection_id where x.id='"+approved.Permit+"' and c.state='active'", "0")
			if writes.Load() != 0 {
				t.Fatal("revoked action")
			}
			return
		}
		if mode == "disconnect" {
			a.drop.Store(true)
		}
		src := postText(t, c, path, workerGoal)
		if mode == "stop" || mode == "revoke_in_flight" {
			select {
			case <-sent:
			case <-time.After(4 * time.Second):
				t.Fatal("not sent")
			}
			if mode == "revoke_in_flight" {
				remoteAPI(t, c, map[string]any{"op": "revoke", "slot": slot.Slot, "revision": 1}, 200)
			} else {
				id := fixture(t, "select id from run.tasks where kind='work' and goal->>'source'='"+src.ID+"'")
				c.expect(t, "/api/tasks/"+id+"/cancel", random(), controlBody(t, id), 200)
			}
			select {
			case <-cancelSeen:
			case <-time.After(3 * time.Second):
				t.Fatal("Stop did not reach remote handler")
			}
		}
		q := " from run.effects where operation_key='app/" + approved.Permit + "'"
		if mode == "header_mismatch" {
			waitValue(t, "select state"+q, "unknown")
			if attempts.Load() != 1 || writes.Load() != 0 {
				t.Fatal("SDK automatically retried")
			}
			return
		}
		status := maps.Clone(approve)
		status["op"] = "status"
		if mode == "revoke_in_flight" {
			waitValue(t, "select state"+q, "unknown")
			if remoteAPI(t, c, status, 200).Status != "unknown" {
				t.Fatal("lost evidence")
			}
			status["op"] = "verify"
			remoteAPI(t, c, status, 403)
			if writes.Load() != 1 || queries.Load() != 0 {
				t.Fatal("revoked credential reuse")
			}
			return
		}
		if mode == "disconnect" || mode == "stop" {
			waitValue(t, "select state"+q, "unknown")
			stopped.Store(true)
		}
		reconcile = func(t *testing.T, c client) {
			if mode == "disconnect" || mode == "stop" {
				if remoteAPI(t, c, status, 200).Status != "unknown" {
					t.Fatal("missing original status")
				}
				remoteAPI(t, c, approve, 403)
				status["op"] = "verify"
				for range 2 {
					if remoteAPI(t, c, status, 200).Status != "succeeded" {
						t.Fatal("missing verified receipt")
					}
				}
				if queries.Load() != 1 {
					t.Fatal("query replay", queries.Load())
				}
			} else {
				waitValue(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and body='"+originalResult+"'", "1")
				if remoteAPI(t, c, status, 200).Status != "succeeded" {
					t.Fatal("missing receipt")
				}
			}
			stopCheck(t, "select state,dispatch_generation"+q, "succeeded|1")
			stopCheck(t, "select count(*) from run.events where consumer='product' and source='mcp' and kind='remote_receipt' and state='done' and payload->>'operation'='app/"+approved.Permit+"' and payload->>'outcome'='succeeded'", "1")
			if writes.Load() != 1 {
				t.Fatal("write count", writes.Load())
			}
			t.Logf("channel=%s mode=%s source=%s effect/key=%s queries=%d", channel, mode, src.ID, fixture(t, "select id,operation_key"+q), queries.Load())
		}
		if mode == "disconnect" {
			jar = c.Jar
			return
		}
		reconcile(t, c)
	}
	if mode != "disconnect" {
		dispatch(t)
		return
	}
	// 先完全退出客户服务。新实例只能凭同一账号与操作键查回执，不能重跑模型或重发。
	if !t.Run("before_restart", dispatch) {
		return
	}
	if jar == nil || reconcile == nil {
		t.Fatal("missing dispatch")
	}
	c := dmClient(t, controlledDM{reply: func(runtime.ModelSpec) runtime.ModelReply {
		t.Error("unexpected inference after restart")
		return runtime.ModelReply{FinishReason: "stop"}
	}}, "publish_complete", func(d *runtime.Database) { d.TestRemote = a.config; t.Setenv(runtime.DevKey, synthetic) })
	c.Jar = jar
	reconcile(t, c)
}
