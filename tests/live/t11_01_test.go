package live

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

const workerGoal = "请原样交付两行校对结果，保留空格。"
const originalResult = "校对完成  17\n第二行  25"

func grantWorker(t *testing.T, bot string, n int) {
	t.Helper()
	allowWork(t, bot, workerGoal)
	fixture(t, `insert into run.dispatch_scopes(tenant_id,consumer,admission_limit) select tenant_id,'runtime',4 from app.bots where id='`+bot+`' on conflict(tenant_id,consumer) do update set admission_limit=4`)
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['task.action','task.plan','task.child','files.task'],
 constraints=constraints||'{"handoff_read_tokens":2048,"bot_workers":%d,"account_workers":3,"proofs":{"send":{"kind":"delivery","title":"发送校对结果"}}}',revision=revision+1 where constraints->>'bot'='%s'`, n, bot))
}

func TestT1101(t *testing.T) {
	t.Run("claim_restart", testChildClaim)
	t.Run("independent_session", func(t *testing.T) {
		entered := make(chan runtime.ModelSpec, 2)
		release := make(chan struct{})
		calls := make(chan runtime.ModelSpec, 8)
		c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
			if s.Purpose == "work" {
				entered <- s
				select {
				case <-release:
				case <-time.After(10 * time.Second):
				}
				return runtime.ModelReply{FinishReason: "stop", Text: originalResult}
			}
			if len(s.ToolSpecs) != 1 || s.ToolSpecs[0].Name != "TaskAction" {
				t.Error("聊天工具越界")
				return runtime.ModelReply{}
			}
			calls <- s
			if strings.Contains(s.Messages[len(s.Messages)-1].Content, workerGoal) && len(calls) == 1 {
				return decisionReply(s, `{"task_description":"校对","actions":[{"op":"start"}],"reply":"已受理校对。"}`)
			}
			return decisionReply(s, `{"task_description":"","actions":[],"reply":"还在这里。"}`)
		}}, "publish_complete")
		path, bot := dmSetup(t, c)
		grantWorker(t, bot, 1)
		fixture(t, `update app.grants set constraints=constraints||'{"root_workers":1}',revision=revision+1 where constraints->>'bot'='`+bot+"';")
		src := postText(t, c, path, workerGoal)
		q := " from run.tasks where owner_bot_id='" + bot + "'"
		waitValue(t, "select count(*)"+q+" and kind='child' and state='running'", "1")
		var spec runtime.ModelSpec
		select {
		case spec = <-entered:
		case <-time.After(3 * time.Second):
			t.Fatal("没有副模型调用")
		}
		raw, _ := json.Marshal(spec.Messages)
		if len(spec.InputIDs) != 1 || spec.InputIDs[0] != src.ID || len(spec.ToolSpecs) != 0 || !strings.Contains(string(raw), workerGoal) || !strings.Contains(string(raw), "context.jsonl") {
			t.Fatal("未收到受权原文或存在额外工具")
		}
		stopCheck(t, "select body from app.messages where reply_to_id='"+src.ID+"'", "已受理校对。")
		stopCheck(t, "select count(distinct session_id)"+q, "2")
		stopCheck(t, "select count(*) from app.context_reads where run_id='"+spec.RunID+"' and adopted_by is not null", "1")
		stopCheck(t, "select count(*) from run.bot_leases where bot_id='"+bot+"' and owner_run_id is not null", "0")
		stopCheck(t, "select app.child_capacity(w) from run.tasks w where root_id='"+spec.RootID+"' and kind='work'", "f")
		testCapacityPredicate(t, spec.RootID)
		for _, body := range []string{"还在线吗", "再回答一次"} {
			ask := postText(t, c, path, body)
			waitValue(t, "select body from app.messages where reply_to_id='"+ask.ID+"'", "还在这里。")
		}
		close(release)
		waitValue(t, "select count(*)"+q+" and state='succeeded'", "2")
		stopCheck(t, "select checkpoint#>>'{plan,steps,0,status}'"+q+" and kind='work'", "completed")
		stopCheck(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and body='"+originalResult+"'", "1")
		stopCheck(t, "select count(*) from run.events where source='child_done' and bot_id='"+bot+"' and state='done'", "1")
		stopCheck(t, "select count(*) from app.reservations where root_id='"+spec.RootID+"' and state='settled'", "2")
		stopCheck(t, "select count(*) from run.effects where root_id='"+spec.RootID+"' and tool_name='multiply_integers'", "0")
		if len(calls) != 3 || len(entered) != 0 {
			t.Fatal("重复调用")
		}
		t.Logf("source=%s root=%s child_run=%s request=%s", src.ID, spec.RootID, spec.RunID, spec.RequestID)
	})
	for _, n := range []int{1, 2} {
		t.Run(fmt.Sprintf("bot_limit_%d", n), func(t *testing.T) { testWorkerLimit(t, n, 3) })
	}
	t.Run("account_limit_1", func(t *testing.T) { testWorkerLimit(t, 2, 1) })
	for _, n := range []int{4, 5, 8, 9} {
		t.Run(fmt.Sprintf("parts_%d", n), func(t *testing.T) { testWorkParts(t, n) })
	}
	t.Run("delivery", testChildDelivery)
	t.Run("tool", testChildTool)
	t.Run("group_late", testChildWave)
	t.Run("stop_late", testChildStop)
}

func TestChildPickProcess(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" || len(os.Args) < 2 || os.Args[len(os.Args)-1] != "child-pick" {
		return
	}
	cfg, err := runtime.ReadDevConfig("../../deploy/dev.toml")
	check(t, err)
	var gen int64
	pool := runtimePool(t)
	check(t, pool.QueryRow(t.Context(), `select generation from run.pick(null,$1,$2::jsonb||'{"DM":true,"TurnVersion":2,"Child":true}')`, random()[:32], cfg.Dispatch).Scan(&gen))
	fmt.Printf("claim=%d\n", gen)
}

func testChildClaim(t *testing.T) { checkChildClaim(t, false) }

// 独立等待真实观察点，仍使用原模型的硬期限，不把续租当作模型输出。
func TestChildObservation(t *testing.T) { checkChildClaim(t, true) }

func checkChildClaim(t *testing.T, observe bool) {
	var second string
	var bot, root string
	if !t.Run("freeze", func(t *testing.T) {
		c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
			return decisionReply(s, `{"task_description":"校对","actions":[{"op":"start"}],"reply":""}`)
		}}, "publish_complete")
		var path string
		path, bot = dmSetup(t, c)
		grantWorker(t, bot, 1)
		fixture(t, `update app.grants set constraints=constraints||'{"reply_policy":"on_completion"}',revision=revision+1 where constraints->>'bot'='`+bot+"';")
		// 零工作名额时先持久受理，不得抢占聊天。
		fixture(t, "update run.worker_gate set slots=0")
		src := postText(t, c, path, workerGoal)
		q := " from run.tasks where owner_bot_id='" + bot + "'"
		waitValue(t, "select state"+q, "ready")
		root = fixture(t, "select root_id"+q)
		if observe {
			other := postText(t, c, path, workerGoal)
			waitValue(t, "select state"+q+" and goal->>'source'='"+other.ID+"'", "ready")
			second = fixture(t, "select root_id"+q+" and goal->>'source'='"+other.ID+"'")
			// 双进程只争第一项，第二项在观察期间到达。
			fixture(t, "update run.events set available_at=clock_timestamp()+interval '20 seconds' where root_id='"+second+"' and kind='task_resume'")
		}
		stopCheck(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"'", "0")
		stopCheck(t, "select children_started from run.root_scopes where id='"+root+"'", "0")
	}) {
		return
	}
	fixture(t, "update run.worker_gate set draining=true,slots=3")
	cfg, err := runtime.ReadDevConfig("../../deploy/dev.toml")
	check(t, err)
	pool := runtimePool(t)
	var gen int64
	check(t, pool.QueryRow(t.Context(), `select generation from run.pick(null,$1,$2::jsonb||'{"DM":true,"TurnVersion":2,"Child":true}')`, random()[:32], cfg.Dispatch).Scan(&gen))
	if gen != 0 {
		t.Fatal("冻结后仍可领取")
	}
	fixture(t, "update run.worker_gate set draining=false")
	exe, err := os.Executable()
	check(t, err)
	start := make(chan struct{})
	results := make(chan string, 2)
	for range 2 {
		go func() {
			<-start
			cmd := exec.CommandContext(t.Context(), exe, "-test.run=^TestChildPickProcess$", "child-pick")
			b, e := cmd.Output()
			if e != nil {
				results <- "failed"
				return
			}
			results <- strings.Split(string(b), "\n")[0]
		}()
	}
	close(start)
	x, y := <-results, <-results
	t.Log(x, y)
	if x+y != "claim=0claim=1" && y+x != "claim=0claim=1" {
		t.Fatal("竞争未唯一获胜")
	}
	stopCheck(t, "select children_started from run.root_scopes where id='"+root+"'", "0")
	// 进程退出，事件租约真实到期后只回收原发生项。
	time.Sleep(5100 * time.Millisecond)
	var id string
	worker := random()[:32]
	check(t, pool.QueryRow(t.Context(), `select event_id,generation from run.pick(null,$1,$2::jsonb||'{"DM":true,"TurnVersion":2,"Child":true}')`, worker, cfg.Dispatch).Scan(&id, &gen))
	if gen != 2 {
		t.Fatal("失租后未换代", gen)
	}
	account := fixture(t, "select authority_snapshot->>'account' from run.root_scopes where id='"+root+"'")
	var run string
	var generation int64
	check(t, pool.QueryRow(t.Context(), "select rid,run_gen from run.admit_child($1,$2,$3,$4)", id, worker, gen, account).Scan(&run, &generation))
	if _, err = pool.Exec(t.Context(), "select run.admit_child($1,$2,$3,$4)", id, worker, gen, account); err == nil {
		t.Fatal("旧领取复用")
	}
	stopCheck(t, "select children_started from run.root_scopes where id='"+root+"'", "1")
	t.Log("event", id, "run", run)
	if observe {
		started := time.Now()
		for _, at := range []time.Duration{59999 * time.Millisecond, 60 * time.Second, 95 * time.Second} {
			for time.Until(started.Add(at)) > 4*time.Second {
				time.Sleep(4 * time.Second)
				_, err = pool.Exec(t.Context(), "select run.step_lease($1,$2,$3,'renew')", run, worker, generation)
				check(t, err)
			}
			time.Sleep(time.Until(started.Add(at)))
			var ok bool
			check(t, pool.QueryRow(t.Context(), "select run.running($1,$2,$3)", run, worker, generation).Scan(&ok))
			if !ok {
				t.Fatal("观察点丢失原许可", at)
			}
			t.Log("观察点", at, "实际", time.Since(started))
			if at == 60*time.Second {
				var pick int64
				check(t, pool.QueryRow(t.Context(), `select generation from run.pick(null,$1,$2::jsonb||'{"DM":true,"TurnVersion":2,"Child":true}')`, random()[:32], cfg.Dispatch).Scan(&pick))
				if pick != 0 {
					t.Fatal("时长跨界使同 Bot 额外领取")
				}
				fixture(t, "select app.request_cancel(app.lock_task_control(t)) from run.tasks t where root_id='"+second+"' and kind='work'")
				stopCheck(t, "select children_started from run.root_scopes where id='"+second+"'", "0")
			}
		}
		stopCheck(t, "select count(*) from run.runs where root_id='"+root+"' and mode='work'", "1")
		stopCheck(t, "select count(*) from run.effects where originating_run_id='"+run+"'", "0")
	}
	// 已入场但没有派发证据时模拟丢失进程，沿原任务与会话换代。
	fixture(t, "update run.runs set claim_until=clock_timestamp()-interval '1 second' where id='"+run+"'")
	_, err = pool.Exec(t.Context(), "select run.reap_child()")
	check(t, err)
	check(t, pool.QueryRow(t.Context(), `select event_id,generation from run.pick(null,$1,$2::jsonb||'{"DM":true,"TurnVersion":2,"Child":true}')`, worker, cfg.Dispatch).Scan(&id, &gen))
	if gen != 3 {
		t.Fatal(gen)
	}
	var next string
	check(t, pool.QueryRow(t.Context(), "select rid from run.admit_child($1,$2,$3,$4)", id, worker, gen, account).Scan(&next))
	stopCheck(t, "select count(distinct session_id),count(distinct task_id) from run.runs where id in ('"+run+"','"+next+"')", "1|1")
	stopCheck(t, "select children_started from run.root_scopes where id='"+root+"'", "1")
	t.Log("resumed", next)
	// 准入到模型派发之间可能丢失模型容量。复用相同事件和首启，不留虚假运行。
	var runGen int64
	runGen, err = strconv.ParseInt(fixture(t, "select claim_generation from run.runs where id='"+next+"'"), 10, 64)
	check(t, err)
	_, err = pool.Exec(t.Context(), "select run.step_lease($1,$2,$3,'yielded')", next, worker, runGen)
	check(t, err)
	stopCheck(t, "select count(*) from run.tasks where root_id='"+root+"' and state='ready'", "2")
	stopCheck(t, "select state from run.events where id='"+id+"'", "ready")
	stopCheck(t, "select count(*) from run.sessions where writer_owner='"+next+"'", "0")
	time.Sleep(120 * time.Millisecond)
	var again string
	check(t, pool.QueryRow(t.Context(), `select event_id,generation from run.pick(null,$1,$2::jsonb||'{"DM":true,"TurnVersion":2,"Child":true}')`, worker, cfg.Dispatch).Scan(&again, &gen))
	if again != id || gen != 4 {
		t.Fatal("未退还原事件", again, gen)
	}
	check(t, pool.QueryRow(t.Context(), "select run_gen from run.admit_child($1,$2,$3,$4)", again, worker, gen, account).Scan(&runGen))
	stopCheck(t, "select children_started from run.root_scopes where id='"+root+"'", "1")
	stopCheck(t, "select count(*) from run.runs where root_id='"+root+"' and mode='work' and state='active'", "1")
	// 只清退本次测试产生的运行许可，沿生产事务核销。
	fixture(t, "select app.request_cancel(app.lock_task_control(t)) from run.tasks t where root_id='"+root+"' and kind='work'")
	stopCheck(t, "select count(*) from run.tasks where root_id='"+root+"' and state='cancelled'", "2")
}

func testChildStop(t *testing.T) {
	start := make(chan struct{}, 1)
	finish := make(chan struct{})
	returned := make(chan struct{}, 1)
	ids := make(chan string, 1)
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.Purpose == "work" {
			start <- struct{}{}
			select {
			case <-finish:
			case <-time.After(8 * time.Second):
			}
			returned <- struct{}{}
			return runtime.ModelReply{FinishReason: "stop", Text: "迟到的工作结果"}
		}
		if strings.Contains(s.Messages[len(s.Messages)-1].Content, "忙时追问") {
			return decisionReply(s, `{"task_description":"","actions":[],"reply":"可以继续问。"}`)
		}
		if strings.Contains(s.Messages[len(s.Messages)-1].Content, "停止本次校对") {
			return decisionReply(s, `{"task_description":"停止校对","actions":[{"op":"stop","task_id":"`+(<-ids)+`"}],"reply":"已停止。"}`)
		}
		return decisionReply(s, `{"task_description":"校对","actions":[{"op":"start"}],"reply":"我来校对。"}`)
	}}, "publish_complete")
	path, bot := dmSetup(t, c)
	grantWorker(t, bot, 1)
	postText(t, c, path, workerGoal)
	select {
	case <-start:
	case <-time.After(3 * time.Second):
		t.Fatal("没有认领")
	}
	q := " from run.tasks where owner_bot_id='" + bot + "'"
	for _, question := range []string{"忙时追问一", "忙时追问二"} {
		ask := postText(t, c, path, question)
		waitValue(t, "select body from app.messages where reply_to_id='"+ask.ID+"'", "可以继续问。")
	}
	stopCheck(t, "select count(*)"+q+" and kind='child' and state='running'", "1")
	ids <- fixture(t, "select id"+q+" and kind='work'")
	postText(t, c, path, "停止本次校对")
	waitValue(t, "select count(*)"+q+" and state='cancelled' and cancel_epoch=1", "2")
	close(finish)
	<-returned
	stopCheck(t, "select count(*) from app.messages where sender_id='"+bot+"' and body='迟到的工作结果'", "0")
	stopCheck(t, "select count(*) from run.effects where task_id in(select id"+q+") and state='unknown'", "1")
	stopCheck(t, "select count(*) from run.events where bot_id='"+bot+"' and kind='stop' and payload->>'status'='stopped'", "1")
}

func testWorkerLimit(t *testing.T, n, account int) {
	entered := make(chan string, 4)
	done := make(chan struct{})
	defer func() {
		select {
		case <-done:
		default:
			close(done)
		}
	}()
	model := controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.Purpose == "work" {
			entered <- s.RunID
			select {
			case <-done:
			case <-time.After(7 * time.Second):
			}
			return runtime.ModelReply{FinishReason: "stop", Text: originalResult}
		}
		return decisionReply(s, `{"task_description":"校对","actions":[{"op":"start"}],"reply":"收到。"}`)
	}}
	c := dmClient(t, model, "publish_complete")
	path, bot := dmSetup(t, c)
	grantWorker(t, bot, n)
	if account < n {
		fixture(t, fmt.Sprintf(`update app.grants set constraints=constraints||'{"account_workers":%d}',revision=revision+1 where constraints->>'bot'='%s'`, account, bot))
	}
	// 第二个空闲消费者另有一个模型槽。两端同账户、同 Bot、同事件账本。
	config, err := os.ReadFile("../../deploy/dev.toml")
	check(t, err)
	name := t.TempDir() + "/worker.toml"
	check(t, os.WriteFile(name, []byte(strings.Replace(string(config), "model_slots = 2", "model_slots = 3", 1)), 0600))
	cfg, err := runtime.ReadDevConfig(name)
	check(t, err)
	second, err := runtime.OpenDMs(t.Context(), cfg.Database, model, false, func(string) {})
	check(t, err)
	defer second.Close()
	postText(t, c, path, workerGoal)
	select {
	case <-entered:
	case <-time.After(3 * time.Second):
		t.Fatal("首位未启动")
	}
	postText(t, c, path, workerGoal)
	q := " from run.tasks where owner_bot_id='" + bot + "'"
	waitValue(t, "select count(*)"+q+" and kind='work' and state='ready'", "1")
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	result := make(chan error, 1)
	go func() { result <- second.ProcessChild(ctx) }()
	if min(n, account) == 1 {
		check(t, <-result)
		stopCheck(t, "select count(*)"+q+" and kind='child'", "1")
	} else {
		select {
		case <-entered:
		case err := <-result:
			t.Fatal("没有并行", err)
		case <-time.After(3 * time.Second):
			t.Fatal("第二位未启动")
		}
		stopCheck(t, "select count(*)"+q+" and kind='child' and state='running'", "2")
	}
	close(done)
	if min(n, account) == 2 {
		check(t, <-result)
	}
	waitValue(t, "select count(*)"+q+" and state='succeeded'", "4")
	stopCheck(t, "select count(*) from app.messages where sender_id='"+bot+"' and body='"+originalResult+"'", "2")
}

func testChildWave(t *testing.T) {
	started := make(chan struct{}, 1)
	finish := make(chan struct{})
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.Purpose == "work" {
			started <- struct{}{}
			select {
			case <-finish:
			case <-time.After(8 * time.Second):
			}
			return runtime.ModelReply{FinishReason: "stop", Text: originalResult}
		}
		if len(s.ToolSpecs) == 1 && s.ToolSpecs[0].Name == "TaskAction" {
			return decisionReply(s, `{"task_description":"校对","actions":[{"op":"start"}],"reply":"收到。"}`)
		}
		return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "pass_" + s.RequestID, Name: "SendMessage", Arguments: `{"body":"Pass"}`}}
	}}, "publish_complete")
	_, bot := dmSetup(t, c)
	peer := c.create(t, random()).Bot.ID
	grantWorker(t, bot, 1)
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['group.chat'],constraints=constraints||'{"group_bots":["%s","%s"]}',revision=revision+1 where constraints->>'bot'='%s'`, bot, peer, bot))
	room := makeGroup(t, c, bot, peer)
	ask := groupInput(t, c, room, workerGoal, bot, peer)
	select {
	case <-started:
	case <-time.After(4 * time.Second):
		t.Fatal("群工作未认领")
	}
	wave := "select wave_epoch,wave#>>'{current,state}' from app.rooms where id='" + room + "'"
	waitValue(t, wave, "1|closed")
	groupInput(t, c, room, "下一轮", peer)
	waitValue(t, wave, "2|closed")
	close(finish)
	waitValue(t, "select count(*) from app.messages where room_id='"+room+"' and reply_to_id='"+ask.ID+"' and wave_epoch is null and body='"+originalResult+"'", "1")
	stopCheck(t, wave, "2|closed")
	t.Log("room", room, "source", ask.ID)
}

// 仅作存储门反例。回滚专库内的合成并发，不把它列为实际启动了五个孩子。
func testCapacityPredicate(t *testing.T, root string) {
	t.Helper()
	stopCheck(t, `begin;
 update app.grants set constraints=constraints||'{"root_workers":9,"account_workers":8,"bot_workers":8}'
  where id=(select (authority_snapshot->>'grant')::uuid from run.root_scopes where id='`+root+`');
 do $$
 declare p run.tasks; c run.tasks; a run.runs; s uuid; child uuid; rid uuid;
 begin
  select * into strict p from run.tasks where root_id='`+root+`' and kind='work';
  select * into strict c from run.tasks where parent_id=p.id;
  select * into strict a from run.runs where id=c.first_run_id;
  if not app.child_capacity(p) then raise check_violation;end if;
  for i in 1..2 loop
   child:=uuidv7();rid:=uuidv7();
   insert into run.sessions(tenant_id,bot_tenant_id,bot_id,kind,config_version,scope_ref,writer_epoch,writer_owner,writer_until)
   values(c.tenant_id,c.tenant_id,c.owner_bot_id,'child',1,jsonb_build_object('schema_version',1,'task',child,'root',p.root_id),1,rid,a.claim_until)
    returning id into s;
   insert into run.tasks(id,tenant_id,root_id,parent_id,owner_bot_tenant_id,owner_bot_id,session_id,kind,goal,constraints,
    authority_ref,state,checkpoint,request_hash,deadline,first_run_id,first_started_at)
   values(child,c.tenant_id,c.root_id,c.id,c.tenant_id,c.owner_bot_id,s,'child',c.goal,c.constraints,c.authority_ref,
    'running',c.checkpoint,c.request_hash,c.deadline,rid,clock_timestamp());
   insert into run.runs(id,tenant_id,root_id,session_id,mode,event_refs,claim_owner,claim_generation,claim_until,
    session_writer_epoch,root_cancel_epoch,checkpoint,task_id,foreground)
   values(rid,c.tenant_id,c.root_id,s,'work',a.event_refs,uuidv7(),a.claim_generation+i,a.claim_until,1,0,a.checkpoint,child,false);
   if app.child_capacity(p) is distinct from (i=1) then raise check_violation;end if;
  end loop;
  update run.runs set state='yielded',ended_at=clock_timestamp() where id=rid;
  if not app.child_capacity(p) then raise check_violation;end if;
  update run.root_scopes set children_started=7 where id=p.root_id;
  if not app.child_capacity(p) then raise check_violation;end if;
  update run.root_scopes set children_started=8 where id=p.root_id;
  if app.child_capacity(p) then raise check_violation;end if;
 end $$;
 select 'bounded';
 rollback;`, "bounded")
}

// 独立专库保留超时后的待核账目，不给后面的用例释放未知效果占用的额度。
type deadlineDM struct {
	failEarly bool
	resume    chan struct{}
	runtime.ModelInterface
	started chan runtime.ModelSpec
	ended   chan error
}

func (m deadlineDM) Complete(ctx context.Context, r *runtime.ModelRequest) (runtime.ModelReply, error) {
	s, err := r.Claim()
	if err != nil {
		return runtime.ModelReply{}, err
	}
	if s.Purpose == "work" {
		m.started <- s
		if m.failEarly {
			select {
			case <-m.resume:
			case <-ctx.Done():
			}
			return runtime.ModelReply{}, context.DeadlineExceeded
		}
		<-ctx.Done()
		m.ended <- ctx.Err()
		return runtime.ModelReply{}, ctx.Err()
	}
	v := decisionReply(s, `{"task_description":"校对","actions":[{"op":"start"}],"reply":"收到。"}`)
	v.RequestID = s.RequestID
	v.ProviderRequestID = "fixture-" + s.RequestID
	v.Usage = runtime.Usage{State: "confirmed", Input: 100, Output: 12}
	return v, nil
}

func TestChildNoReceipt(t *testing.T) {
	checkChildMissing(t, false)
}

func TestChildExpiredReceipt(t *testing.T) {
	checkChildMissing(t, true)
}

func checkChildMissing(t *testing.T, expired bool) {
	m := deadlineDM{started: make(chan runtime.ModelSpec, 2), failEarly: true, resume: make(chan struct{})}
	c := dmClient(t, m, "publish_complete")
	path, bot := dmSetup(t, c)
	grantWorker(t, bot, 1)
	postText(t, c, path, workerGoal)
	select {
	case s := <-m.started:
		if expired {
			// 只令派发回执过期，保留工作会话写权。迟到只能作为核查证据。
			fixture(t, "update run.effects set dispatch_until=clock_timestamp()-interval '1 second' where originating_run_id='"+s.RunID+"'")
		}
		close(m.resume)
		waitValue(t, "select state from run.effects where originating_run_id='"+s.RunID+"'", "unknown")
		checkPendingChild(t, s, expired)
	case <-time.After(4 * time.Second):
		t.Fatal("未启动")
	}
}

func checkPendingChild(t *testing.T, s runtime.ModelSpec, late bool) {
	t.Helper()
	waitValue(t, "select count(*) from run.tasks where root_id='"+s.RootID+"' and state='waiting' and wait_spec->>'reason'='verification_required'", "2")
	stopCheck(t, "select count(*) from run.runs where root_id='"+s.RootID+"' and state='active'", "0")
	stopCheck(t, "select count(*) from run.sessions where writer_owner='"+s.RunID+"'", "0")
	stopCheck(t, "select count(*) from app.reservations where root_id='"+s.RootID+"' and state='disputed'", "1")
	stopCheck(t, "select count(*) from run.events where root_id='"+s.RootID+"' and source='child_done'", "0")
	if late {
		stopCheck(t, "select count(*) from run.effects f, jsonb_array_elements(f.dispatch_evidence->'events') item where originating_run_id='"+s.RunID+"' and item->>'phase'='late'", "1")
	}
}

func TestChildDeadline(t *testing.T) {
	m := deadlineDM{started: make(chan runtime.ModelSpec, 2), ended: make(chan error, 2)}
	c := dmClient(t, m, "publish_complete")
	path, bot := dmSetup(t, c)
	grantWorker(t, bot, 1)
	src := postText(t, c, path, workerGoal)
	var s runtime.ModelSpec
	select {
	case s = <-m.started:
	case <-time.After(4 * time.Second):
		t.Fatal("未启动")
	}
	began := time.Now()
	select {
	case err := <-m.ended:
		if err != context.DeadlineExceeded || time.Now().Before(s.Deadline) || time.Since(began) < 43*time.Second {
			t.Fatal("正常调用提前取消", err, time.Since(began))
		}
	case <-time.After(50 * time.Second):
		t.Fatal("硬期限未生效")
	}
	q := " from run.effects where originating_run_id='" + s.RunID + "'"
	waitValue(t, "select count(*)"+q+" and state='unknown'", "1")
	waitValue(t, "select count(*) from run.runs where root_id='"+s.RootID+"' and state='active'", "0")
	stopCheck(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"'", "1")
	stopCheck(t, "select children_started from run.root_scopes where id='"+s.RootID+"'", "1")
	stopCheck(t, "select count(*)"+q, "1")
	checkPendingChild(t, s, false)
	t.Log("硬期限", time.Since(began), "run", s.RunID, "request", s.RequestID)
}

// 一次获准交办，多个独立段落共用原始要求。分别阻塞工作者，逐次检查递补和最终交付。
func testWorkParts(t *testing.T, total int) {
	const goal = "分段校对"
	raw := "分段校对，逐项仅返回结果，按原序换行合并。"
	var output []string
	for i := 1; i <= total; i++ {
		raw += fmt.Sprintf("%d.%c ", i, []rune("甲乙丙丁戊己庚辛壬")[i-1])
		output = append(output, fmt.Sprintf("第%d项", i))
	}
	raw = strings.TrimSpace(raw)
	type part struct {
		n       int
		release chan struct{}
	}
	started := make(chan part, 8)
	abort := make(chan struct{})
	model := controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.Purpose != "work" {
			return decisionReply(s, `{"task_description":"分段校对","actions":[{"op":"start"}],"reply":"已受理分段校对。"}`)
		}
		var n int
		if len(s.Messages) != 2 || !strings.Contains(s.Messages[1].Content, raw) {
			t.Error("丢失原文")
			return runtime.ModelReply{}
		}
		if _, err := fmt.Sscanf(s.Messages[1].Content, `{"part":%d}`, &n); err != nil || n < 1 || n > total {
			t.Error("分配范围丢失")
			return runtime.ModelReply{}
		}
		p := part{n, make(chan struct{})}
		started <- p
		select {
		case <-p.release:
		case <-abort:
		}
		return runtime.ModelReply{FinishReason: "stop", Text: fmt.Sprintf("第%d项", n)}
	}}
	c := dmClient(t, model, "publish_complete")
	path, bot := dmSetup(t, c)
	grantWorker(t, bot, 5)
	allowWork(t, bot, raw)
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['task.parts'],
 constraints=constraints||'{"work_parts":{"goal":"%s","count":%d},"account_workers":5,"work_tokens":16384}', revision=revision+1 where constraints->>'bot'='%s';
 update run.dispatch_scopes set admission_limit=6 where tenant_id=(select tenant_id from app.bots where id='%s') and consumer='runtime';
 update run.worker_gate set slots=0`, goal, total, bot, bot))
	defer fixture(t, "update run.worker_gate set slots=256")
	src := postText(t, c, path, raw)
	if total > 8 {
		waitValue(t, "select payload->>'status' from run.events where source='task_action' and root_id=(select origin from app.dm_inputs where source_id='"+src.ID+"')", "denied")
		stopCheck(t, "select count(*) from run.tasks where owner_bot_id='"+bot+"'", "0")
		stopCheck(t, "select children_started from run.root_scopes where id=(select origin from app.dm_inputs where source_id='"+src.ID+"')", "0")
		return
	}
	waitValue(t, "select body from app.messages where reply_to_id='"+src.ID+"'", "已受理分段校对。")
	root := fixture(t, "select origin from app.dm_inputs where source_id='"+src.ID+"'")
	q := " from run.tasks where root_id='" + root + "' and kind='child'"
	counts := func(want string) {
		t.Helper()
		waitValue(t, "select count(*) filter(where state='running'), count(*) filter(where state='ready'),count(first_run_id),(select children_started from run.root_scopes where id='"+root+"')"+q, want)
	}
	counts(fmt.Sprintf("0|%d|0|0", total))
	stopCheck(t, "select count(distinct session_id)"+q, fmt.Sprint(total))
	replayDecision(t, src.ID)
	config, err := os.ReadFile("../../deploy/dev.toml")
	check(t, err)
	name := t.TempDir() + "/pool.toml"
	check(t, os.WriteFile(name, []byte(strings.NewReplacer("model_slots = 2", "model_slots = 5", "execution_slots = 5", "execution_slots = 7").Replace(string(config))), 0600))
	cfg, err := runtime.ReadDevConfig(name)
	check(t, err)
	dm, err := runtime.OpenDMs(t.Context(), cfg.Database, model, false, func(string) {})
	check(t, err)
	ctx, cancel := context.WithCancel(t.Context())
	errs := make(chan error, 4)
	finished := make(chan bool, 4)
	defer func() {
		cancel()
		close(abort)
		for range 4 {
			<-finished
		}
		dm.Close()
	}()
	for range 4 {
		go func() {
			defer func() { finished <- true }()
			for ctx.Err() == nil {
				if e := dm.ProcessChild(ctx); e != nil {
					if ctx.Err() == nil {
						errs <- e
					}
					return
				}
				time.Sleep(40 * time.Millisecond)
			}
		}()
	}
	fixture(t, "update run.worker_gate set slots=5")
	parts := map[int]chan struct{}{}
	wait := func() {
		t.Helper()
		select {
		case p := <-started:
			if parts[p.n] != nil {
				t.Fatal("重复分配", p.n)
			}
			parts[p.n] = p.release
		case e := <-errs:
			t.Fatal(e)
		case <-time.After(4 * time.Second):
			t.Fatal("工作者没有递补", fixture(t, "select state,wait_spec->>'reason'"+q))
		}
	}
	for range 3 {
		wait()
	}
	counts(fmt.Sprintf("3|%d|3|3", total-3))
	if parts[1] == nil || parts[2] == nil || parts[3] == nil {
		t.Fatal("未按序认领前三项")
	}
	active := []int{2, 1, 3}
	for i := 4; i <= total; i++ {
		close(parts[active[0]])
		wait()
		if parts[i] == nil {
			t.Fatal("递补乱序", i)
		}
		active = append(active[1:], i)
		counts(fmt.Sprintf("3|%d|%d|%d", total-i, i, i))
	}
	stopCheck(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"'", "1")
	for i := len(active) - 1; i >= 0; i-- {
		close(parts[active[i]])
	}
	counts(fmt.Sprintf("0|0|%d|%d", total, total))
	waitValue(t, "select count(*) from run.events where root_id='"+root+"' and source='child_done' and state='done'", fmt.Sprint(total))
	stopCheck(t, "select body from app.messages where reply_to_id='"+src.ID+"' and body<>'已受理分段校对。'", strings.Join(output, "\n"))
	stopCheck(t, "select count(*) from app.reservations where root_id='"+root+"' and state='settled'", fmt.Sprint(total+1))
	stopCheck(t, "select count(*) from run.tasks where root_id='"+root+"' and state='succeeded'", fmt.Sprint(total+1))
	t.Log("同根首启", total, "峰值 3", root)
}

func testChildDelivery(t *testing.T) {
	cluster := strings.Repeat("👩🏽‍💻", 70) + strings.Repeat("a\u0301", 60) + strings.Repeat("🇨🇳", 50)
	for _, tc := range []struct{ name, mode, output, want string }{
		{"plain180", "plain", cluster, "inline"},
		{"plain181", "plain", cluster + "字", "original"},
		{"code", "code", "x := 1\n", "original"},
		{"document", "document", strings.Repeat("原句  保留\n", 100), "original"},
		{"conclusion", "summary", "中间结果 17 + 25", "summary"},
		{"attachment_retry", "both", "请查收原件。", "summary"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			goal := "按指定方式交付校对成果，" + tc.mode
			if tc.mode == "both" {
				dir := t.TempDir()
				check(t, os.Chmod(dir, 0700))
				t.Setenv("HISUDA_FILE_VOLUME", dir)
				goal = "发我已授权的原件并另发结论。"
			} else if tc.mode == "summary" {
				goal = "只要结论。"
			}
			summaries := make(chan string, 4)
			c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
				switch s.Purpose {
				case "work":
					if tc.mode == "both" && !strings.Contains(s.Messages[1].Content, "version_id") {
						t.Error("缺授权附件")
					}
					return runtime.ModelReply{FinishReason: "stop", Text: tc.output}
				case "dm.summary":
					if len(s.Messages) != 2 || len(s.ToolSpecs) != 0 || !strings.Contains(s.Messages[1].Content, tc.output) || !strings.Contains(s.Messages[1].Content, goal) || !strings.Contains(s.Messages[1].Content, "requirements") {
						t.Error("总结缺成果或最新要求，或具有写工具")
					}
					summaries <- s.RequestID
					// 明确完成但无正文，仅补该摘要一次。
					if tc.mode == "both" && len(summaries) == 1 {
						return runtime.ModelReply{FinishReason: "stop", Text: " "}
					}
					return runtime.ModelReply{FinishReason: "stop", Text: "合计 42。"}
				default:
					return decisionReply(s, `{"task_description":"校对","actions":[{"op":"start"}],"reply":"我来处理。" }`)
				}
			}}, "publish_complete")
			path, bot := dmSetup(t, c)
			grantWorker(t, bot, 1)
			allowWork(t, bot, goal)
			fixture(t, "update app.grants set constraints=constraints||jsonb_build_object('work_delivery','"+tc.mode+"'),revision=revision+1 where constraints->>'bot'='"+bot+"'")
			var share struct {
				ID string `json:"share_id"`
			}
			if tc.mode == "both" {
				fileGrant(t, bot)
				content := []byte("合计 42。")
				u := beginUpload(t, c, content, "原件.txt", "")
				filePartRequest(t, c, u, 0, content, 200)
				finishUpload(t, c, u, true)
				room := fixture(t, "select default_dm_id from app.bots where id='"+bot+"'")
				read(t, c.call(t, "/api/files/"+u.File+"/versions/1/share", random(), fmt.Sprintf(`{"version":1,"room_id":"%s"}`, room), 200), &share)
			}
			src := postText(t, c, path, goal)
			q := " from app.messages m join app.publications p on p.message_id=m.id where m.reply_to_id='" + src.ID + "'"
			waitValue(t, "select count(*) from run.tasks where owner_bot_id='"+bot+"' and state='succeeded'", "2")
			want, count, body := 0, 2, tc.output
			if tc.want == "summary" {
				want, body = 1, "合计 42。"
			}
			if tc.mode == "both" {
				want, count = 2, 3
				stopCheck(t, "select count(*)"+q+" and m.file_share='"+share.ID+"' and p.receipts->>'file_share'=m.file_share::text", "1")
			}
			stopCheck(t, "select count(*)"+q, strconv.Itoa(count))
			stopCheck(t, "select count(*)"+q+" and m.body='"+body+"' and p.receipts->>'delivery_mode'='"+tc.want+"'", "1")
			if len(summaries) != want {
				t.Fatal("总结次数错误", len(summaries), want)
			}
			stopCheck(t, "select count(*) from app.reservations where root_id=(select root_id from run.tasks where owner_bot_id='"+bot+"' and kind='work') and state='settled'", strconv.Itoa(want+2))
		})
	}
}

func testChildTool(t *testing.T) {
	const url = "https://www.gsb.stanford.edu/faculty-research/working-papers/generative-ai-work"
	kinds := []string{"screenshot"}
	if os.Getenv("HISUDA_TEST_PUBLIC_READ") == "1" {
		kinds = append(kinds, "page")
	}
	for _, kind := range kinds {
		t.Run(kind, func(t *testing.T) {
			dest := "isolated://" + random()
			goal := "请截取专用测试窗口并校验摘要。"
			if kind == "page" {
				dest = url
				goal = "请联网核对论文页标题，给出来源。"
			}
			c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
				if s.Purpose != "work" {
					return decisionReply(s, `{"task_description":"核对来源","actions":[{"op":"start"}],"reply":"我来核对。"}`)
				}
				body := s.Messages[1].Content
				if !strings.Contains(body, goal) || !strings.Contains(body, dest) || !strings.Contains(body, "sha256") || !strings.Contains(body, "untrusted") || kind == "page" && !strings.Contains(body, "Generative AI") {
					t.Error("缺专用读取证据")
				}
				return runtime.ModelReply{FinishReason: "stop", Text: "已核对来源。"}
			}}, "publish_complete", func(db *runtime.Database) {
				if kind == "screenshot" {
					db.CaptureChild = captureWindow(t, dest)
				}
			})
			path, bot := dmSetup(t, c)
			grantWorker(t, bot, 1)
			allowWork(t, bot, goal)
			fixture(t, "update app.grants set actions=actions||array['information.read."+kind+"'],constraints=constraints||jsonb_build_object('work_read',jsonb_build_object('kind','"+kind+"','target','"+dest+"')),revision=revision+1 where constraints->>'bot'='"+bot+"'")
			src := postText(t, c, path, goal)
			waitValue(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and body='已核对来源。'", "1")
			q := " from run.effects where tool_name='" + kind + "' and task_id in (select id from run.tasks where owner_bot_id='" + bot + "' and kind='child')"
			stopCheck(t, "select count(*)"+q+" and state='succeeded' and dispatch_generation=1 and receipt->>'effect'=id::text and receipt->>'sha256' ~ '^[0-9a-f]{64}$'", "1")
			t.Log(fixture(t, "select id||' '||(receipt->>'sha256')"+q))
		})
	}
}

// 新建私有 X 服务，仅捕获自己绘制的窗口。没有连接用户桌面的能力。
func captureWindow(t *testing.T, target string) runtime.ChildReader {
	dir := t.TempDir()
	return func(ctx context.Context, kind, dest, effect string, until time.Time, current func(context.Context) bool) (json.RawMessage, error) {
		if kind != "screenshot" || target != dest || !current(ctx) {
			return nil, fmt.Errorf("未授权")
		}
		// Xvfb 的独立帧缓冲是 XWD。窗口可见后只读一次。
		cmd := exec.CommandContext(ctx, "xvfb-run", "-a", "-s", "-screen 0 320x200x24 -nolisten tcp -fbdir "+dir,
			"sh", "-ec", `xmessage -title HisudaTest -geometry 280x150+10+10 -timeout 2 'HiSuda dedicated screen' &
   pid=$!
   trap 'kill "$pid" 2>/dev/null || true' EXIT
   for i in $(seq 1 30); do
     if xwininfo -name HisudaTest 2>/dev/null | grep -q IsViewable; then
       sleep 0.1
       cat "$1/Xvfb_screen0"
       exit 0
     fi
     sleep 0.05
   done
   exit 1`, "capture", dir)
		cmd.Env = []string{"PATH=/usr/bin:/bin", "HOME=" + dir, "LC_ALL=C"}
		data, err := cmd.Output()
		if err != nil {
			return nil, err
		}
		if len(data) < 320*200*4 || binary.BigEndian.Uint32(data[16:]) != 320 || binary.BigEndian.Uint32(data[20:]) != 200 || !current(ctx) {
			return nil, fmt.Errorf("窗口无效")
		}
		if err = os.WriteFile(filepath.Join(dir, effect+".xwd"), data, 0600); err != nil {
			return nil, err
		}
		return json.Marshal(map[string]any{"effect": effect, "url": dest, "accessed": time.Now().UTC(), "sha256": fmt.Sprintf("%x", sha256.Sum256(data)), "result": "XWD 320x200", "license": "dedicated test window"})
	}
}

// 100 个独立主体各有自己的原文和授权。并发重放只复用请求键，不复用身份。
func TestChildBurst(t *testing.T) {
	const total = 100
	type subject struct {
		c               client
		path, body, key string
	}
	var jobs [total]subject
	host := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.Purpose == "work" {
			return runtime.ModelReply{FinishReason: "stop", Text: "已核对。"}
		}
		return decisionReply(s, `{"task_description":"校对编号","actions":[{"op":"start"}],"reply":"已受理。" }`)
	}}, "publish_complete")
	fixture(t, "update run.worker_gate set slots=0")
	defer fixture(t, "update run.worker_gate set slots=256")
	ids := make([]string, 0, total)
	for i := range jobs {
		c := separate(t, host)
		c.Timeout = 30 * time.Second
		path, bot := dmSetup(t, c)
		goal := fmt.Sprintf("单独核对本次编号 %03d。", i)
		grantWorker(t, bot, 1)
		allowWork(t, bot, goal)
		jobs[i] = subject{c, path, fmt.Sprintf(`{"version":1,"body":"%s"}`, goal), random()}
		ids = append(ids, "'"+bot+"'")
	}
	send := func() map[int]int {
		ready, begin, results := make(chan struct{}, total), make(chan struct{}), make(chan int, total)
		for _, j := range jobs {
			go func() {
				ready <- struct{}{}
				<-begin
				results <- decision(t, j.c, j.path, j.key, j.body)
			}()
		}
		for range jobs {
			<-ready
		}
		close(begin)
		codes := map[int]int{}
		for range jobs {
			codes[<-results]++
		}
		return codes
	}
	first := send()
	t.Log("同时提交", first)
	if first[202] == 0 || first[202]+first[429]+first[503] != total {
		t.Fatal("提交响应异常", first)
	}
	again := send()
	t.Log("原键重放", again)
	if again[202] != total {
		t.Fatal("重放未核齐", again)
	}
	filter := " in (" + strings.Join(ids, ",") + ")"
	q := " from run.tasks where owner_bot_id" + filter
	// 真实异步准入可等待，检查每个账户都有进展。
	waitAll := func(sql string) {
		t.Helper()
		end := time.Now().Add(90 * time.Second)
		var got string
		for time.Now().Before(end) {
			got = fixture(t, sql)
			if got == strconv.Itoa(total) {
				return
			}
			time.Sleep(300 * time.Millisecond)
		}
		t.Fatalf("实得 %s，状态 %s", got, fixture(t, "select state,count(*)"+q+" group by state"))
	}
	stopCheck(t, "select count(*) from app.dm_inputs where bot_id"+filter, "100")
	waitAll("select count(distinct tenant_id)" + q + " and kind='work' and state='ready'")
	stopCheck(t, "select count(*)"+q, "100")
	stopCheck(t, "select sum(children_started) from run.root_scopes where id in (select root_id"+q+")", "0")
	fixture(t, "update run.worker_gate set slots=3")
	waitAll("select count(distinct tenant_id)" + q + " and kind='work' and state='succeeded'")
	stopCheck(t, "select count(*),count(distinct root_id),count(distinct first_run_id)"+q+" and kind='child'", "100|100|100")
	stopCheck(t, "select count(*) from app.messages where sender_id"+filter+" and body='已核对。'", "100")
}
