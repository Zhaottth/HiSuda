package live

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/modelcontextprotocol/go-sdk/mcp"
)

type taskParams struct {
	mcp.ParamsBase
	Responses mcp.InputResponseMap `json:"inputResponses,omitempty"`
	ID        string               `json:"taskId"`
}
type taskReply struct {
	mcp.ResultBase
	Requests mcp.InputRequestMap `json:"inputRequests,omitempty"`
	Type     string              `json:"resultType"`
	ID       string              `json:"taskId,omitempty"`
	Status   string              `json:"status,omitempty"`
	Created  time.Time           `json:"createdAt,omitzero"`
	Updated  time.Time           `json:"lastUpdatedAt,omitzero"`
	TTL      int                 `json:"ttlMs,omitempty"`
	Poll     int                 `json:"pollIntervalMs,omitempty"`
	Result   *mcp.CallToolResult `json:"result,omitempty"`
}
type asyncNode struct {
	needInput              bool
	updates                atomic.Int32
	id                     string
	started, gets, cancels atomic.Int32
	ready, cancelled       atomic.Bool
}

func (n *asyncNode) server(t *testing.T) *mcp.Server {
	caps := &mcp.ServerCapabilities{Tools: &mcp.ToolCapabilities{}}
	caps.AddExtension("io.modelcontextprotocol/tasks", nil)
	m := mcp.NewServer(&mcp.Implementation{Name: "tasks", Version: "1"}, &mcp.ServerOptions{Capabilities: caps, SupportedProtocolVersions: []string{modern}})
	n.id = random()
	file := filepath.Join(t.TempDir(), n.id)
	now := time.Now().UTC()
	state := func() *taskReply {
		return &taskReply{Type: "complete", ID: n.id, Status: "working", Created: now, Updated: time.Now().UTC(), TTL: 120000, Poll: 250}
	}
	m.AddTool(lookupTool(40), func(ctx context.Context, r *mcp.CallToolRequest) (*mcp.CallToolResult, error) {
		n.started.Add(1)
		meta, _ := json.Marshal(r.Params.Meta)
		if !strings.Contains(string(meta), "io.modelcontextprotocol/tasks") {
			return nil, errors.New("missing extension")
		}
		f, e := os.OpenFile(file, os.O_CREATE|os.O_WRONLY|os.O_EXCL, 0600)
		if e != nil {
			return nil, e
		}
		defer f.Close()
		if _, e = f.Write(r.Params.Arguments); e != nil {
			return nil, e
		}
		return &mcp.CallToolResult{}, f.Sync()
	})
	m.AddReceivingMiddleware(func(next mcp.MethodHandler) mcp.MethodHandler {
		return func(ctx context.Context, method string, req mcp.Request) (mcp.Result, error) {
			res, e := next(ctx, method, req)
			if method == "tools/call" && e == nil {
				seed := state()
				seed.Type = "task"
				return seed, nil
			}
			return res, e
		}
	})
	for _, method := range []string{"tasks/get", "tasks/cancel", "tasks/update"} {
		check(t, mcp.AddReceivingCustomMethod(m, method, func(ctx context.Context, _ *mcp.ServerSession, p *taskParams) (*taskReply, error) {
			b, e := os.ReadFile(file)
			if e != nil || p.ID != n.id {
				return nil, errors.New("unknown task")
			}
			if method == "tasks/cancel" {
				n.cancels.Add(1)
				n.cancelled.Store(true)
				return &taskReply{Type: "complete"}, nil
			}
			if method == "tasks/update" {
				answer, ok := p.Responses["format"].(*mcp.ElicitResult)
				if !ok || answer.Action != "accept" || answer.Content["format"] != "short" || n.updates.Add(1) != 1 {
					return nil, errors.New("answer rejected")
				}
				n.ready.Store(true)
				return &taskReply{Type: "complete"}, nil
			}
			n.gets.Add(1)
			st := state()
			if n.cancelled.Load() {
				st.Status = "cancelled"
			} else if n.ready.Load() {
				st.Status = "completed"
				st.Result = remoteResult(string(b))
			} else if n.needInput {
				st.Status = "input_required"
				st.Requests = mcp.InputRequestMap{"format": &mcp.ElicitParams{Mode: "form", Message: "Output length", RequestedSchema: json.RawMessage(`{"additionalProperties":false,"properties":{"format":{"enum":["short","long"],"type":"string"}},"required":["format"],"type":"object"}`)}}
			}
			return st, nil
		}))
	}
	return m
}

// 新测试进程只从本轮专库和进程管道接收隔离档案，不能依靠内存续接。
func TestRemoteRecoveryProcess(t *testing.T) {
	if os.Getenv("HISUDA_RECOVER_TEST") != "1" {
		t.Skip("launched by TestT1404")
	}
	var data struct {
		Profile   runtime.RemoteProfile
		Synthetic string
		Key       [32]byte
		Effect    string
	}
	check(t, json.NewDecoder(os.Stdin).Decode(&data))
	cfg := &runtime.RemoteConfig{Profiles: map[string]runtime.RemoteProfile{"demo": data.Profile}, Key: data.Key}
	dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.Purpose != "work" {
			t.Error("new main request")
		}
		return runtime.ModelReply{FinishReason: "stop", Text: originalResult}
	}}, "publish_complete", func(d *runtime.Database) { d.TestRemote = cfg; t.Setenv(runtime.DevKey, data.Synthetic) })
	waitValue(t, "select count(*) from run.tasks where state='succeeded' and root_id=(select root_id from run.effects where id='"+data.Effect+"')", "2")
}

func TestT1404(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	for _, mode := range []string{"form", "url", "expired", "task", "update", "cancel", "lost_cancel", "disconnect"} {
		t.Run(mode, func(t *testing.T) { testRemoteWait(t, mode) })
	}
}
func testRemoteWait(t *testing.T, mode string) {
	synthetic := random()
	n := new(asyncNode)
	var a *isolatedIssuer
	m := testNode(modern)
	var calls atomic.Int32
	var op atomic.Value
	opaque := "opaque-" + random()
	if mode == "update" || mode == "task" || mode == "cancel" || mode == "lost_cancel" {
		n.needInput = mode == "update"
		m = n.server(t)
	} else {
		m.AddTool(lookupTool(40), func(ctx context.Context, r *mcp.CallToolRequest) (*mcp.CallToolResult, error) {
			if calls.Add(1) == 1 {
				op.Store(r.Params.Meta["hisuda.dev/operation"])
				if mode == "disconnect" {
					return remoteResult("not delivered"), nil
				}
				ask := &mcp.ElicitParams{Mode: "form", Message: "Choose the output length", RequestedSchema: json.RawMessage(`{"type":"object","properties":{"format":{"type":"string","enum":["short","long"]}},"required":["format"],"additionalProperties":false}`)}
				if mode == "url" {
					ask = &mcp.ElicitParams{Mode: "url", Message: "Open isolated approval", URL: a.profile.Issuer + "/consent/one", ElicitationID: "one"}
				}
				return &mcp.CallToolResult{InputRequests: mcp.InputRequestMap{"choice": ask}, RequestState: opaque}, nil
			}
			answer, ok := r.Params.InputResponses["choice"].(*mcp.ElicitResult)
			if !ok || answer.Action != "accept" || mode == "form" && answer.Content["format"] != "short" || r.Params.RequestState != opaque || op.Load() != r.Params.Meta["hisuda.dev/operation"] {
				t.Error("invalid continuation")
			}
			return remoteResult("17"), nil
		})
	}
	a = newIssuer(t, m, "lookup")
	var jar http.CookieJar
	var effect, bot, source, before string
	if !t.Run("accept", func(t *testing.T) {
		c, path, b := appClient(t, a.config, synthetic)
		bot = b
		jar = c.Jar
		appGrant(t, bot, "lookup")
		slot := a.login(t, c, "one")
		bindLookup(t, c, bot, slot)
		if mode == "disconnect" {
			a.drop.Store(true)
		}
		source = postText(t, c, path, workerGoal).ID
		q := " from run.effects where tool_name='mcp' and task_id in(select id from run.tasks where owner_bot_id='" + bot + "')"
		if mode == "disconnect" {
			waitValue(t, "select state"+q, "unknown")
			stopCheck(t, "select external_ref is null"+q, "t")
			return
		}
		waitValue(t, "select state"+q, "pending")
		effect = fixture(t, "select id"+q)
		before = fixture(t, "select operation_key,args_hash"+q)
		stopCheck(t, "select state from run.events where consumer='product' and source='mcp' and kind='remote_wait' and dedupe_key='"+effect+"'", "parked")
		if strings.Contains(fixture(t, "select continuation_state"+q), opaque) {
			t.Fatal("plaintext request state")
		}
		stopCheck(t, "select count(*) from run.tasks where owner_bot_id='"+bot+"' and state='waiting'", "2")
		stopCheck(t, "select count(*) from run.occupancy where bot_id='"+bot+"'", "0")
		stopCheck(t, "select count(*) from run.sessions where bot_id='"+bot+"' and writer_owner is not null", "0")
		if n.id != "" {
			stopCheck(t, "select external_ref"+q, n.id)
		}
		t.Logf("effect=%s source=%s operation/hash=%s", effect, source, before)
	}) || mode == "disconnect" {
		return
	}
	defer func() {
		if !t.Failed() {
			stopCheck(t, "select state from run.events where consumer='product' and source='mcp' and kind='remote_wait' and dedupe_key='"+effect+"'", "done")
		}
	}()
	if mode == "task" {
		n.ready.Store(true)
		payload, _ := json.Marshal(map[string]any{"synthetic": synthetic, "profile": a.profile, "key": a.config.Key, "effect": effect})
		cmd := exec.CommandContext(t.Context(), os.Args[0], "-test.run=^TestRemoteRecoveryProcess$", "-test.v")
		cmd.Env = append(os.Environ(), "HISUDA_RECOVER_TEST=1")
		cmd.Stdin = bytes.NewReader(payload)
		out, e := cmd.CombinedOutput()
		if e != nil || !bytes.Contains(out, []byte("--- PASS: TestRemoteRecoveryProcess")) {
			t.Fatalf("process failed %v %s", e, out)
		}
		if n.started.Load() != 1 || n.gets.Load() == 0 {
			t.Fatal("not resumed")
		}
	} else {
		c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
			if s.Purpose != "work" {
				t.Error("unexpected inference")
			}
			return runtime.ModelReply{FinishReason: "stop", Text: originalResult}
		}}, "publish_complete", func(d *runtime.Database) { d.TestRemote = a.config; t.Setenv(runtime.DevKey, synthetic) })
		c.Jar = jar
		if mode == "cancel" || mode == "lost_cancel" {
			a.dropCancel.Store(mode == "lost_cancel")
			id := fixture(t, "select id from run.tasks where kind='work' and owner_bot_id='"+bot+"'")
			key, body := random(), controlBody(t, id)
			for range 2 {
				c.expect(t, "/api/tasks/"+id+"/cancel", key, body, 200)
			}
			waitValue(t, "select state from run.effects where id='"+effect+"'", "cancelled")
			if a.dropCancel.Load() || n.cancels.Load() != 1 || n.gets.Load() == 0 || n.started.Load() != 1 {
				t.Fatal("cancel not confirmed")
			}
			return
		}
		if mode == "update" {
			waitValue(t, "select continuation_state->>'input' from run.effects where id='"+effect+"'", "format")
		}
		index := remoteAPI(t, c, nil, 200)
		if len(index.Interactions) != 1 || index.Interactions[0].Effect != effect {
			t.Fatal("incoming interaction missing")
		}
		card := remoteAPI(t, c, map[string]any{"op": "card", "effect": effect}, 200)
		if card.Nonce == "" {
			t.Fatal("card nonce")
		}
		p := map[string]any{"op": "answer", "nonce": card.Nonce, "effect": effect, "answer": "short"}
		if mode == "url" {
			if card.URL != a.profile.Issuer+"/consent/one" {
				t.Fatal("domain")
			}
			p["answer"] = "accept"
		}
		if mode == "expired" {
			fixture(t, "update run.effects set continuation_state=continuation_state||jsonb_build_object('expires',clock_timestamp()),next_check_at=clock_timestamp() where id='"+effect+"'")
			remoteAPI(t, c, p, 403)
			waitValue(t, "select state from run.effects where id='"+effect+"'", "unknown")
			return
		}
		bad := map[string]any{"op": "answer", "nonce": card.Nonce, "effect": effect, "answer": "accept"}
		if mode == "url" {
			bad["answer"] = "short"
		}
		remoteAPI(t, c, bad, 403)
		remoteAPI(t, c, p, 200)
		remoteAPI(t, c, p, 403)
		waitValue(t, "select count(*) from app.messages where reply_to_id='"+source+"' and body='"+originalResult+"'", "1")
		if mode == "update" {
			if n.updates.Load() != 1 || n.started.Load() != 1 {
				t.Fatal("task update replay")
			}
		} else if calls.Load() != 2 {
			t.Fatal("input replay")
		}
	}
	stopCheck(t, "select operation_key,args_hash from run.effects where id='"+effect+"' and state='succeeded'", before)
}
