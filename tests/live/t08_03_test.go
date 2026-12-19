package live

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
	"github.com/Zhaottth/HiSuda/internal/server"
)

// Pin one synthetic input and verify the committed hold before using the
// test credential. A timeout, a rejected stream or an unknown receipt spends
// the single attempt too.
const sdkPrompt = "List the English names of the integers from one to twenty in order, separated by spaces. No other text."

type sdkProbe struct {
	providers.OpenAISDK
	t              *testing.T
	live           bool
	started        atomic.Bool
	replayRejected bool
}

func (*sdkProbe) Complete(context.Context, *runtime.ModelRequest) (runtime.ModelReply, error) {
	return runtime.ModelReply{}, errors.New("stream_required")
}

func (p *sdkProbe) Stream(ctx context.Context, r *runtime.ModelRequest, emit func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
	if !p.started.CompareAndSwap(false, true) {
		return runtime.ModelEnd{}, errors.New("test_budget_exhausted")
	}
	hold := fixture(p.t, `select h.reserved_amount from app.reservations h join run.effects f on h.effect_id=f.id
		where h.root_id=f.root_id and f.executor='runtime' and f.kind='model' and f.state='dispatching'
		and f.dispatch_generation=1 and f.dispatch_evidence#>>'{events,0,phase}'='authorized'
		and f.dispatch_evidence#>>'{events,0,request_started_at}' is not null
		and h.state='open' and h.reserved_amount between 1 and 100000 and h.expires_at>clock_timestamp()
		and h.limit_snapshot->>'purpose'='dev_chat' and h.limit_snapshot->>'config'='openai-astra-chat-low-v1'
		and h.limit_snapshot#>>'{price,input}'='8' and h.limit_snapshot#>>'{price,output}'='40'
		and jsonb_array_length(f.args_ref#>'{spec,Messages}')=3
		and f.args_ref#>>'{spec,Messages,2,role}'='user'
		and starts_with(f.args_ref#>>'{spec,Messages,2,content}','`+sdkPrompt+`')`)
	if hold == "" || strings.Contains(hold, "\n") {
		return runtime.ModelEnd{}, errors.New("missing_sdk_hold")
	}
	p.t.Log("reserved development micro-units", hold)
	if !p.live {
		// Invalidate the credential after reservation. Never send an offline
		// request, even if the SDK ignored the changed account.
		p.t.Setenv(runtime.DevKey, "")
	}
	end, err := p.OpenAISDK.Stream(ctx, r, emit)
	_, replay := r.Claim()
	p.replayRejected = replay != nil && replay.Error() == "invalid_permit"
	return end, err
}

func TestT0803(t *testing.T) {
	if fixture(t, "select count(*) from app.reservations") != "0" || fixture(t, "select count(*) from run.history_entries") != "0" {
		t.Fatal("fresh isolated test database required")
	}
	live := os.Getenv("HISUDA_LIVE") == "T08.03"
	if live {
		if strings.TrimSpace(os.Getenv(runtime.DevKey)) == "" {
			t.Fatal("missing test credential")
		}
	} else {
		t.Setenv(runtime.DevKey, "offline-account")
	}
	t.Setenv("HISUDA_DEV_TOOLS", "")
	cfg, err := runtime.ReadDevConfig("../../deploy/dev.toml")
	check(t, err)
	probe := &sdkProbe{OpenAISDK: providers.OpenAISDK{Chat: providers.DevSDKProfile()}, t: t, live: live}
	ctx, cancel := context.WithTimeout(t.Context(), 50*time.Second)
	defer cancel()
	var out, diag bytes.Buffer
	start := time.Now()
	code := runtime.ChatSession(ctx, strings.NewReader(sdkPrompt+"\n"), &out, &diag, probe, true, false, cfg.Database, "sdk-once", false)
	t.Log("live", live, "elapsed", time.Since(start), diag.String())
	if !probe.started.Load() || !probe.replayRejected {
		t.Fatal("SDK dispatch permit")
	}
	request := fixture(t, "select replace(request_id::text,'-','') from app.usage")
	if len(request) != 32 || !strings.Contains(diag.String(), "request_id="+request) {
		t.Fatal("usage correlation")
	}
	t.Log("effect, state, amount", fixture(t, "select effect_id,state,consumed_amount from app.reservations"))
	want := "unknown"
	if live {
		want = "confirmed"
	}
	for range 2 {
		state, e := server.Reconcile(t.Context(), cfg.Database, request)
		check(t, e)
		if state != want {
			t.Fatal("reconciliation state", state)
		}
	}
	if !live {
		if code == 0 || out.Len() != 0 || !strings.Contains(diag.String(), "missing_test_key") ||
			fixture(t, `select state='disputed' and reserved_units=reserved_tokens and consumed_amount=0
			and not exists(select from app.ledger_transactions where kind='usage')
			from app.reservations cross join app.quota_periods`) != "t" {
			t.Fatal("unconfirmed receipt must remain held")
		}
		return
	}
	words := strings.ToLower(strings.Join(strings.Fields(out.String()), " "))
	if code != 0 || !strings.HasPrefix(words, "one two three") || !strings.Contains(words, "eighteen nineteen twenty") ||
		!strings.Contains(diag.String(), "state=completed") || !strings.Contains(diag.String(), "usage=confirmed") {
		t.Fatal("missing real SDK completion")
	}
	if fixture(t, `select h.state='settled' and h.consumed_amount=(measurement->>'Input')::int*8+(measurement->>'Output')::int*40
		and h.consumed_amount between 1 and h.reserved_amount and reserved_units=0
		and used_units=(measurement->>'Input')::int+(measurement->>'Output')::int
		and coalesce((measurement->>'CachedInput')::int,0) between 0 and (measurement->>'Input')::int
		and (select count(*) from app.ledger_transactions where kind='usage')=1
		and (select sum(amount_micro) from app.ledger_entries)=0
		from app.reservations h cross join app.usage_revisions cross join app.quota_periods`) != "t" {
		t.Fatal("usage must settle exactly once")
	}
	t.Log("cache known, subset", fixture(t, `select measurement->>'CacheKnown',measurement->>'CachedInput' from app.usage_revisions`))
}

// The server creates real role-specific permits and settles controlled replies.
// This test must never send a second external request.
type sdkRoles struct {
	providers.OpenAISDK
	calls chan runtime.ModelSpec
}

func (m *sdkRoles) Complete(_ context.Context, r *runtime.ModelRequest) (runtime.ModelReply, error) {
	s, err := r.ClaimDispatch()
	if err != nil {
		return runtime.ModelReply{}, err
	}
	if err = m.ValidateModel(s); err != nil {
		return runtime.ModelReply{}, err
	}
	select {
	case m.calls <- s:
	default:
		return runtime.ModelReply{}, errors.New("unexpected_extra_request")
	}
	var reply runtime.ModelReply
	switch s.Purpose {
	case "dm.reply":
		if len(s.ToolSpecs) != 1 || s.ToolSpecs[0].Name != "TaskAction" {
			return reply, errors.New("unexpected_catalog")
		}
		if strings.Contains(s.Messages[len(s.Messages)-1].Content, workerGoal) {
			reply = decisionReply(s, `{"task_description":"校对","actions":[{"op":"start"}],"reply":"已受理。"}`)
		} else {
			reply = decisionReply(s, `{"task_description":"","actions":[],"reply":"已记录。"}`)
		}
	case "work":
		reply = runtime.ModelReply{FinishReason: "stop", Text: originalResult}
	default:
		return reply, errors.New("unexpected_purpose")
	}
	reply.RequestID = s.RequestID
	reply.ProviderRequestID = "fixture-" + s.RequestID
	reply.Usage = runtime.Usage{State: "confirmed", Input: 100, Output: 12, CacheKnown: true, CachedInput: 15}
	return reply, nil
}

func (*sdkRoles) Stream(context.Context, *runtime.ModelRequest, func(runtime.ModelDelta) error) (runtime.ModelEnd, error) {
	return runtime.ModelEnd{}, errors.New("unexpected_stream")
}

func TestSDKRoles(t *testing.T) {
	if os.Getenv("HISUDA_LIVE") != "" {
		t.Fatal("isolated database only")
	}
	m := &sdkRoles{calls: make(chan runtime.ModelSpec, 3)}
	c := dmClient(t, m, "publish_complete", func(*runtime.Database) {
		m.Chat = providers.DevSDKProfile()
		m.Work = providers.DevSDKProfile()
	})
	path, bot := dmSetup(t, c)
	grantWorker(t, bot, 1)
	historyAccess(t, bot, true)
	const private = "PRIVATE_HISTORY_SENTINEL"
	first := postText(t, c, path, private)
	waitValue(t, "select body from app.messages where reply_to_id='"+first.ID+"'", "已记录。")
	src := postText(t, c, path, workerGoal)
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and body='"+originalResult+"'", "1")
	if len(m.calls) != 3 {
		t.Fatal("missing SDK route")
	}
	<-m.calls
	chat, work := <-m.calls, <-m.calls
	main, _ := json.Marshal(chat.Messages)
	child, _ := json.Marshal(work.Messages)
	if !bytes.Contains(main, []byte(private)) || bytes.Contains(child, []byte(private)) || !bytes.Contains(child, []byte(workerGoal)) ||
		chat.Account != work.Account || chat.RootID != work.RootID || chat.RunID == work.RunID || chat.RequestID == work.RequestID ||
		chat.Purpose != "dm.reply" || work.Purpose != "work" || len(work.ToolSpecs) != 0 || len(work.InputIDs) != 1 || work.InputIDs[0] != src.ID {
		t.Fatal("role, history or input isolation failed")
	}
	stopCheck(t, `select count(distinct f.session_id),count(distinct h.limit_snapshot->>'purpose'),count(distinct f.request_id),sum(h.consumed_amount)
		from app.reservations h join run.effects f on f.id=h.effect_id
		where h.state='settled' and f.root_id='`+work.RootID+`'`, "2|2|2|2560")
	t.Logf("source=%s root=%s chat=%s worker=%s workerRun=%s", src.ID, chat.RootID, chat.RequestID, work.RequestID, work.RunID)
}
