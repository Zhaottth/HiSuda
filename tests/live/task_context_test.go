package live

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"os"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

// 只在测试中挡住领取，三次受理仍走真实 HTTPS 和原事务。
func threeQuestions(t *testing.T, c client, path string) []string {
	t.Helper()
	tx, err := runtimePool(t).Begin(t.Context())
	check(t, err)
	defer tx.Rollback(context.Background())
	_, err = tx.Exec(t.Context(), "select pg_advisory_xact_lock(70401)")
	check(t, err)
	first := postText(t, c, path, "报告写到哪了")
	key := random()
	const q = `{"version":1,"body":"引用哪些资料"}`
	var second, replay accepted
	read(t, c.call(t, path, key, q, 202), &second)
	third := postText(t, c, path, "改成英文")
	c.CloseIdleConnections()
	read(t, c.call(t, path, key, q, 202), &replay)
	if second != replay || first.Seq >= second.Seq || second.Seq >= third.Seq {
		t.Fatal("receipt or order")
	}
	check(t, tx.Commit(t.Context()))
	return []string{first.ID, second.ID, third.ID}
}

func TestTaskContextBatch(t *testing.T) {
	t.Run("ordered", func(t *testing.T) {
		calls := make(chan runtime.ModelSpec, 8)
		c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
			calls <- s
			r := workReply(s)
			if len(s.InputIDs) > 1 {
				ids, _ := json.Marshal(s.InputIDs)
				r.Call.Arguments = fmt.Sprintf(`{"body":"没有报告进度或引用证据。请确认英文版的目标。","answered":%s}`, ids)
			}
			return r
		}}, "publish_complete")
		path, bot := dmSetup(t, c)
		historyAccess(t, bot, true)
		ids := threeQuestions(t, c, path)
		var s runtime.ModelSpec
		select {
		case s = <-calls:
		case <-time.After(4 * time.Second):
			t.Fatal("missing request")
		}
		if !slices.Equal(s.InputIDs, ids) {
			t.Errorf("ordered sources got %d want 3", len(s.InputIDs))
		}
		tail := s.Messages[len(s.Messages)-1].Content
		if !strings.Contains(tail, "task_index") || !strings.Contains(tail, "报告写到哪了") || !strings.Contains(tail, "引用哪些资料") || !strings.Contains(tail, "改成英文") {
			t.Error("incomplete request")
		}
		waitValue(t, "select count(*) from run.events where bot_id='"+bot+"' and source='dm' and state='done'", "3")
		if t.Failed() {
			return
		}
		waitValue(t, "select count(*) from app.dm_inputs where bot_id='"+bot+"' and answer_id is not null and model_id is not null", "3")
		if len(calls) != 0 || fixture(t, "select count(*) from run.history_entries where session_id=(select main_session_id from app.bots where id='"+bot+"') and entry_kind='user_input'") != "3" {
			t.Fatal("duplicate request or lost input")
		}
		postText(t, c, path, "继续")
		select {
		case next := <-calls:
			if len(next.Messages) != 3 || !strings.Contains(next.Messages[0].Content, "引用哪些资料") {
				t.Error("closed batch missing")
			}
		case <-time.After(4 * time.Second):
			t.Fatal("missing continuation")
		}
	})
	t.Run("split_and_compact", func(t *testing.T) {
		c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
			if !strings.Contains(s.Messages[len(s.Messages)-1].Content, "task_index") {
				t.Error("missing index")
			}
			if s.OutputMode == "context.compact" {
				return runtime.ModelReply{FinishReason: "stop", Text: `{"summary":"closed replies only"}`}
			}
			return workReply(s)
		}}, "publish_complete")
		path, bot := dmSetup(t, c)
		historyAccess(t, bot, true)
		tx, err := runtimePool(t).Begin(t.Context())
		check(t, err)
		defer tx.Rollback(context.Background())
		_, err = tx.Exec(t.Context(), "select pg_advisory_xact_lock(70401)")
		check(t, err)
		for n := 0; n < 4; n++ {
			postText(t, c, path, fmt.Sprint(n)+strings.Repeat("中", 310))
		}
		check(t, tx.Commit(t.Context()))
		waitValue(t, "select count(*) from app.dm_inputs where bot_id='"+bot+"' and answer_id is not null", "4")
		if fixture(t, "select count(*) from run.effects where session_id=(select main_session_id from app.bots where id='"+bot+"') and args_ref#>>'{spec,OutputMode}'='context.compact' and state='succeeded'") == "0" {
			t.Fatal("no compaction")
		}
	})
	t.Run("ambiguous_or_stale_index", func(t *testing.T) {
		c, path, first, who := planSetup(t, planJSON)
		bot := who["bot"]
		postText(t, c, path, planQuestion)
		taskScope := " from run.tasks where owner_bot_id='" + bot + "'"
		waitValue(t, "select count(*)"+taskScope+" and state='waiting'", "2")
		message := postText(t, c, path, "它的进展如何")
		waitValue(t, "select count(*) from app.dm_inputs where source_id='"+message.ID+"' and answer_id is not null", "1")
		if got := fixture(t, "select jsonb_array_length((args_ref#>>'{spec,Messages,0,content}')::jsonb#>'{task_index,items}'),strpos(args_ref#>>'{spec,ToolSpecs,0,InputSchema}','amend') from run.effects f join app.dm_inputs i on i.model_id=f.id where i.source_id='"+message.ID+"'"); got != "2|0" {
			t.Fatal("ambiguous target", got)
		}
		fixture(t, "update app.messages set message_revision=message_revision+1 where id=(select (goal->>'source')::uuid from run.tasks where id='"+first+"')")
		stale := postText(t, c, path, "那另一份呢")
		waitValue(t, "select r.state from run.runs r join app.dm_inputs i on r.root_id=i.origin where i.source_id='"+stale.ID+"'", "failed")
		if fixture(t, "select count(*)"+taskScope) != "2" || fixture(t, "select count(*) from app.dm_inputs where source_id='"+stale.ID+"' and answer_id is null and model_id is null") != "1" {
			t.Fatal("index failure treated as empty")
		}
	})
	t.Run("source_changed", func(t *testing.T) {
		entered := make(chan struct{})
		release := make(chan struct{})
		defer close(release)
		c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
			close(entered)
			select {
			case <-release:
			case <-t.Context().Done():
			}
			r := workReply(s)
			ids, _ := json.Marshal(s.InputIDs)
			r.Call.Arguments = fmt.Sprintf(`{"body":"stale","answered":%s}`, ids)
			return r
		}}, "publish_complete")
		path, bot := dmSetup(t, c)
		ids := threeQuestions(t, c, path)
		select {
		case <-entered:
		case <-time.After(4 * time.Second):
			t.Fatal("no sealed request")
		}
		fixture(t, "update app.messages set message_revision=message_revision+1 where id='"+ids[1]+"'")
		release <- struct{}{}
		waitValue(t, "select count(*) from run.runs where session_id=(select main_session_id from app.bots where id='"+bot+"') and state<>'active'", "1")
		if fixture(t, "select count(*) from app.dm_inputs where bot_id='"+bot+"' and model_id is not null and answer_id is null") != "3" || fixture(t, "select count(*) from app.messages where sender_id='"+bot+"'") != "0" {
			t.Fatal("stale secondary input permitted release")
		}
	})
	t.Run("partial_answer", func(t *testing.T) {
		calls := make(chan runtime.ModelSpec, 4)
		c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
			calls <- s
			r := workReply(s)
			answered := s.InputIDs
			if len(s.InputIDs) == 3 && strings.Contains(s.Messages[len(s.Messages)-1].Content, "引用哪些资料") {
				answered = s.InputIDs[1:2]
			}
			ids, _ := json.Marshal(answered)
			r.Call.Arguments = fmt.Sprintf(`{"body":"暂无可核实的资料。","answered":%s}`, ids)
			return r
		}}, "publish_complete")
		path, bot := dmSetup(t, c)
		historyAccess(t, bot, true)
		ids := threeQuestions(t, c, path)
		waitValue(t, "select source_id from app.dm_inputs where bot_id='"+bot+"' and answer_id is not null", ids[1])
		<-calls
		follow := postText(t, c, path, "还有两问")
		select {
		case next := <-calls:
			if !slices.Equal(next.InputIDs, []string{ids[0], ids[2], follow.ID}) || len(next.Messages) != 3 || next.Messages[0].Content != "引用哪些资料" {
				t.Fatal("partial coverage jumped a hole")
			}
		case <-time.After(4 * time.Second):
			t.Fatal("unanswered sources missing")
		}
		waitValue(t, "select count(*) from app.dm_inputs where bot_id='"+bot+"' and answer_id is not null", "4")
	})
	t.Run("interruption", func(t *testing.T) {
		entered := make(chan struct{})
		calls := make(chan runtime.ModelSpec, 4)
		model := frameProvider{script: func(ctx context.Context, s runtime.ModelSpec, emit func(runtime.ModelDelta) error) error {
			key := s.RequestID
			data := rec(key, "open", `,"content_kind":"text"`) + rec(key, "append", `,"segment_seq":1,"text":"prefix"`)
			if len(calls) == 0 {
				calls <- s
				if err := emit(runtime.ModelDelta{Text: data}); err != nil {
					return err
				}
				close(entered)
				select {
				case <-ctx.Done():
					return nil
				case <-time.After(4 * time.Second):
					return fmt.Errorf("no interruption")
				}
			}
			calls <- s
			ids, _ := json.Marshal(s.InputIDs)
			return emit(runtime.ModelDelta{Text: data + rec(key, "seal", `,"last_segment_seq":1,"answered":`+string(ids))})
		}}
		c := dmClient(t, model, "publish_frames")
		path, bot := dmSetup(t, c)
		first := postText(t, c, path, "第一问")
		select {
		case <-entered:
		case <-time.After(4 * time.Second):
			t.Fatal("no prefix")
		}
		tx, err := runtimePool(t).Begin(t.Context())
		check(t, err)
		defer tx.Rollback(context.Background())
		_, err = tx.Exec(t.Context(), "select pg_advisory_xact_lock(70401)")
		check(t, err)
		next := postText(t, c, path, "再问")
		third := postText(t, c, path, "第三问")
		check(t, tx.Commit(t.Context()))
		waitValue(t, "select state from app.messages where reply_to_id='"+next.ID+"'", "published")
		<-calls
		s := <-calls
		if !slices.Equal(s.InputIDs, []string{first.ID, next.ID, third.ID}) || !strings.Contains(s.Messages[1].Content, "prefix") || !strings.Contains(s.Messages[1].Content, "task_index") {
			t.Error("unanswered source, index or interrupted prefix missing")
		}
		if fixture(t, "select state from app.messages where reply_to_id='"+first.ID+"'") != "interrupted" {
			t.Fatal("lost visible prefix")
		}
		waitValue(t, "select count(*) from app.dm_inputs where bot_id='"+bot+"' and answer_id is not null", "3")
	})
}

func TestTaskContextFile(t *testing.T) {
	if os.Getenv("HISUDA_LIVE") != "" {
		t.Fatal("isolated model only")
	}
	volume := t.TempDir()
	check(t, os.Chmod(volume, 0700))
	t.Setenv("HISUDA_FILE_VOLUME", volume)
	p := &computation{delayed: true, release: make(chan struct{}, 1)}
	defer func() {
		select {
		case p.release <- struct{}{}:
		default:
		}
	}()
	entered := make(chan runtime.ModelSpec, 2)
	resume := make(chan struct{})
	defer close(resume)
	model := controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		r := workReply(s)
		if s.OutputMode == "task_act" || s.Messages[0].Content == workQuestion {
			entered <- s
			select {
			case <-resume:
			case <-t.Context().Done():
			}
		} else {
			if len(s.InputIDs) > 1 {
				ids, _ := json.Marshal(s.InputIDs)
				r.Call.Arguments = fmt.Sprintf(`{"body":"暂无已核实的进展或引用，已改为英文。","amend":true,"answered":%s,"amend_source":"%s"}`, ids, s.InputIDs[len(s.InputIDs)-1])
			} else {
				r.Call.Arguments = `{"body":"已记录","amend":true}`
			}
		}
		return r
	}}
	c := dmClient(t, model, "publish_complete", func(d *runtime.Database) { d.AsyncMultiply = p.start })
	path, bot := dmSetup(t, c)
	allowWork(t, bot, workQuestion)
	fileGrant(t, bot)
	fixture(t, `update app.grants set constraints=constraints||'{"handoff_read_tokens":1200}',revision=revision+1 where constraints->>'bot'='`+bot+`'`)
	content := []byte("区域\t金额\n华东\t425\n")
	up := beginUpload(t, c, content, "report.txt", "")
	filePartRequest(t, c, up, 0, content, 200)
	finishUpload(t, c, up, true)
	endpoint := "/api/files/" + up.File + "/versions/1"
	c.expect(t, endpoint+"/share", random(), fmt.Sprintf(`{"version":1,"room_id":"%s"}`, strings.Split(path, "/")[3]), 200)
	goal := postText(t, c, path, workQuestion)
	pool := runtimePool(t)
	lease := func() runtime.TaskContextLease {
		select {
		case s := <-entered:
			if s.OutputMode != "task_act" && (!strings.Contains(s.Messages[1].Content, "task_index") || !strings.Contains(s.Messages[1].Content, "改成英文")) {
				t.Fatal("reentry missing index or corrections")
			}
		case <-time.After(4 * time.Second):
			t.Fatal("missing active run")
		}
		ids := strings.Split(fixture(t, "select r.id,r.claim_owner,r.claim_generation from run.runs r join run.tasks t on t.id=r.task_id where r.state='active' and t.owner_bot_id='"+bot+"'"), "|")
		if len(ids) != 3 {
			t.Fatal("expected active task")
		}
		gen, err := strconv.ParseInt(ids[2], 10, 64)
		check(t, err)
		return runtime.TaskContextLease{Run: ids[0], Worker: ids[1], Generation: gen}
	}
	current := lease()
	query := runtime.TaskContextQuery{TokenLimit: 2048, Remaining: 900}
	fetch := func(q runtime.TaskContextQuery) runtime.TaskContextPage {
		page, err := runtime.ReadTaskContext(t.Context(), pool, current, q)
		check(t, err)
		return page
	}
	deny := func(l runtime.TaskContextLease, q runtime.TaskContextQuery, code string) {
		page, err := runtime.ReadTaskContext(t.Context(), pool, l, q)
		if err == nil || page.JSONL != "" || !strings.Contains(err.Error(), code) {
			t.Fatalf("expected refusal %s got %v", code, err)
		}
	}
	index := fetch(query)
	if index.Revision != 1 || index.JSONL != "" || strings.Contains(string(index.Brief), workQuestion) {
		t.Fatal("unexpected inline context")
	}
	q := query
	q.Ref = index.Ref
	q.Revision = index.Revision
	first := fetch(q)
	if first.Complete || first.Next != 1 || !strings.Contains(first.JSONL, up.ID) || !strings.Contains(first.JSONL, goal.ID) {
		t.Fatal("invalid first range", first.Complete, first.Next, len(first.JSONL), strings.Contains(first.JSONL, up.ID))
	}
	q.Cursor = first.Next
	// 换低权连接后按原版本续读，不依赖本地缓存。
	pool = runtimePool(t)
	rest := fetch(q)
	if !rest.Complete || fmt.Sprintf("%x", sha256.Sum256([]byte(first.JSONL+rest.JSONL))) != index.SHA256 {
		t.Fatal("logical file digest")
	}
	t.Logf("revision 1, directory %d, chunks %d+%d bytes", index.EstimatedTokens, len(first.JSONL), len(rest.JSONL))
	wrong := current
	wrong.Generation++
	deny(wrong, q, "HS002")
	wrong = current
	wrong.Worker = goal.ID
	deny(wrong, q, "HS002")
	bad := q
	bad.PartRefs = []string{bot}
	deny(current, bad, "42501")
	bad = q
	bad.Ref = up.File
	deny(current, bad, "HS010")
	bad = q
	bad.Remaining = 8
	deny(current, bad, "HS005")
	fixture(t, "update app.files set retention_until=clock_timestamp() where id='"+index.Ref+"'")
	deny(current, q, "P0002")
	fixture(t, "update app.files f set retention_until=t.deadline from run.tasks t where t.id=f.task_id and f.id='"+index.Ref+"'")
	if page := fetch(q); page.JSONL != rest.JSONL {
		t.Fatal("non-deterministic read")
	}
	var listed json.RawMessage
	read(t, c.call(t, "/api/files/library", "", "", 200), &listed)
	if strings.Contains(string(listed), "context.jsonl") || strings.Contains(string(listed), index.Ref) || !strings.Contains(string(listed), up.ID) {
		t.Fatal("private file exposed")
	}
	resume <- struct{}{}
	waitValue(t, "select state from run.tasks where owner_bot_id='"+bot+"'", "waiting")
	deny(current, q, "HS002")
	ids := threeQuestions(t, c, path)
	waitValue(t, "select count(*) from app.dm_inputs where bot_id='"+bot+"' and answer_id is not null", "3")
	if fixture(t, "select source_id from app.dm_inputs where bot_id='"+bot+"' and action_id is not null") != ids[2] {
		t.Fatal("wrong amendment")
	}
	supplement := postText(t, c, path, "保留第三张表")
	waitValue(t, "select count(*) from app.dm_inputs where source_id='"+supplement.ID+"' and action_id is not null", "1")
	var change accepted
	read(t, c.call(t, path, random(), fmt.Sprintf(`{"version":1,"reply_to_id":"%s","body":"保留金额，不换算"}`, goal.ID), 202), &change)
	waitValue(t, "select checkpoint->>'constraint_revision' from run.tasks where owner_bot_id='"+bot+"'", "4")
	p.release <- struct{}{}
	current = lease()
	deny(current, q, "HS010")
	index2 := fetch(query)
	if index2.Ref != index.Ref || index2.Revision != 4 || index2.SHA256 == index.SHA256 || !strings.Contains(string(index2.Brief), "保留金额") {
		t.Fatal("revision or brief")
	}
	q.Cursor = 0
	q.Revision = index2.Revision
	q.PartRefs = []string{change.ID}
	last := fetch(q)
	if !last.Complete || !strings.Contains(last.JSONL, "supersedes") || !strings.Contains(last.JSONL, goal.ID) || strings.Contains(last.JSONL, "引用哪些资料") {
		t.Fatal("wrong scope")
	}
	q.PartRefs = []string{ids[2]}
	if !strings.Contains(fetch(q).JSONL, "改成英文") {
		t.Fatal("missing change")
	}
	q.PartRefs = []string{goal.ID}
	if !strings.Contains(fetch(q).JSONL, "superseded_by") {
		t.Fatal("missing supersession")
	}
	if fixture(t, "select count(*) from app.context_reads where adopted_by is not null") != "0" || p.starts.Load() != 1 {
		t.Fatal("read forged adoption or repeated work")
	}
	fixture(t, "delete from app.context_blocks where file_id='"+index.Ref+"' and source_id='"+goal.ID+"'")
	deny(current, q, "HS011")
	q.PartRefs = []string{change.ID}
	c.expect(t, endpoint+"/revoke", random(), fileAction, 200)
	deny(current, q, "42501")
	resume <- struct{}{}
	waitValue(t, "select count(*) from run.runs r join run.tasks t on t.id=r.task_id where t.owner_bot_id='"+bot+"' and r.state='active'", "0")
	if fixture(t, "select count(*) from app.messages where reply_to_id='"+goal.ID+"' and sender_kind='bot'") != "0" {
		t.Fatal("late publication after revocation")
	}
}
