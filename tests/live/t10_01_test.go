package live

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"github.com/jackc/pgx/v5/pgxpool"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
)

const workQuestion = "First use multiply_integers to compute 17 times 25. Wait for the verified product. After it is available, call SendMessage with only the result."

func waitValue(t *testing.T, sql, want string) {
	t.Helper()
	var got string
	for until := time.Now().Add(5 * time.Second); time.Now().Before(until); {
		got = fixture(t, sql)
		if got == want {
			return
		}
		time.Sleep(30 * time.Millisecond)
	}
	t.Fatalf("%s got %s, want %s (%s)", sql, got, want, fixture(t, "select state,phase from run.runs; select kind,state from run.effects;select kind,state,last_error from run.events"))
}

func allowWork(t *testing.T, bot, body string) {
	fixture(t, fmt.Sprintf("update app.grants set actions=actions||array['task.work'],constraints=constraints||jsonb_build_object('work_hash','%x'),revision=revision+1 where constraints->>'bot'='%s'", sha256.Sum256([]byte(body)), bot))
}
func postText(t *testing.T, c client, path, body string) accepted {
	t.Helper()
	b, e := json.Marshal(map[string]any{"body": body, "version": 1})
	check(t, e)
	var m accepted
	read(t, c.call(t, path, random(), string(b), 202), &m)
	return m
}

// The child receives only two integers on stdin. A pipe controls when it
// finishes, so both sides of wait registration are exercised deterministically.
type computation struct {
	delayed bool
	release chan struct{}
	mode    string
	starts  atomic.Int32
}

func (p *computation) start(ctx context.Context, a, b int64) (runtime.ProcessHandle, error) {
	p.starts.Add(1)
	cmd := exec.Command("python3", "-I", "-c", "a,b=map(int,input().split());print(a*b)")
	cmd.Env = []string{"PATH=/usr/bin:/bin"}
	var buf bytes.Buffer
	cmd.Stdout = &buf
	w, e := cmd.StdinPipe()
	if e != nil {
		return runtime.ProcessHandle{}, e
	}
	if e = ctx.Err(); e != nil {
		return runtime.ProcessHandle{}, e
	}
	if e = cmd.Start(); e != nil {
		return runtime.ProcessHandle{}, e
	}
	done := make(chan runtime.ProcessResult, 1)
	finish := func() {
		defer close(done)
		if p.delayed {
			select {
			case <-p.release:
			case <-time.After(12 * time.Second):
			}
		}
		_, err := fmt.Fprintln(w, a, b)
		closeErr := w.Close()
		exit := cmd.Wait()
		if p.mode == "unknown" {
			return
		}
		value, parse := strconv.ParseInt(strings.TrimSpace(buf.String()), 10, 64)
		if err != nil || closeErr != nil || exit != nil || parse != nil {
			done <- runtime.ProcessResult{State: "failed"}
			return
		}
		done <- runtime.ProcessResult{State: "succeeded", Product: &value}
	}
	if p.delayed {
		go finish()
	} else {
		finish()
	}
	return runtime.ProcessHandle{ID: fmt.Sprintf("pid/%d", cmd.Process.Pid), LogRef: "exit/" + random(), Done: done}, nil
}

func workReply(s runtime.ModelSpec) runtime.ModelReply {
	call := runtime.ToolCall{ID: "call_" + s.RequestID, Name: "SendMessage", Arguments: `{"body":"42"}`}
	if s.OutputMode == "task_act" {
		call.Name = "multiply_integers"
		call.Arguments = `{"a":17,"b":25}`
	} else if len(s.Messages) > 1 && strings.Contains(s.Messages[1].Content, "425") {
		call.Arguments = `{"body":"425"}`
	}
	return runtime.ModelReply{FinishReason: "tool_calls", Call: call}
}
func setupWork(t *testing.T, p *computation, m runtime.ModelInterface) (client, string, string) {
	c := dmClient(t, m, "publish_complete", func(d *runtime.Database) { d.AsyncMultiply = p.start })
	path, bot := dmSetup(t, c)
	allowWork(t, bot, workQuestion)
	return c, path, bot
}
func TestT1001(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	live := os.Getenv("HISUDA_LIVE") == "T10.01"
	if live {
		p := &computation{}
		c, path, _ := setupWork(t, p, providers.OpenAI{})
		start := time.Now()
		postText(t, c, path, workQuestion)
		defer func() {
			t.Log(time.Since(start), fixture(t, `select f.id,f.request_id,f.receipt->>'provider',h.state,h.consumed_amount,f.receipt#>>'{usage,Input}',f.receipt#>>'{usage,Output}' from run.effects f join app.reservations h on h.effect_id=f.id`))
		}()
		for end := start.Add(95 * time.Second); time.Now().Before(end); {
			state := fixture(t, "select state from run.tasks")
			if state == "succeeded" || state == "failed" || state == "cancelled" {
				break
			}
			time.Sleep(150 * time.Millisecond)
		}
		if p.starts.Load() != 1 || fixture(t, "select count(*) from app.messages where sender_kind='bot' and body='425'") != "1" || fixture(t, "select count(*) from app.reservations where state='settled'") != "2" {
			t.Fatal("task delivery not verified")
		}
		return
	}
	for i, mode := range []string{"early", "late", "unknown"} {
		t.Run(mode, func(t *testing.T) {
			p := &computation{delayed: mode == "late", release: make(chan struct{}), mode: mode}
			c, path, bot := setupWork(t, p, controlledDM{reply: workReply})
			postText(t, c, path, workQuestion)
			id := fmt.Sprintf("owner_bot_id='%s'", bot)
			if mode == "late" {
				waitValue(t, "select state from run.tasks where "+id, "waiting")
				if fixture(t, `select count(*) from run.occupancy where bot_id='`+bot+`';select count(*) from run.sessions where bot_id='`+bot+`' and writer_owner is not null;select count(*) from run.effects where kind='model' and state in ('dispatching','pending');select count(*) from run.bot_leases where bot_id='`+bot+`' and owner_run_id is not null`) != "0\n0\n0\n0" {
					t.Fatal("waiting kept resources")
				}
				accept(t, c, path)
				waitValue(t, "select count(*) from app.messages where sender_kind='bot' and body='42'", "1")
				if fixture(t, "select count(*) from run.tasks") != fmt.Sprint(i+1) {
					t.Fatal("ordinary chat created task")
				}
				close(p.release)
			}
			if mode == "unknown" {
				waitValue(t, "select wait_spec->>'reason' from run.tasks where "+id, "verification_required")
				if fixture(t, "select count(*) from run.effects where state='unknown'") != "1" {
					t.Fatal("lost unknown")
				}
				return
			}
			waitValue(t, "select state from run.tasks where "+id, "succeeded")
			if p.starts.Load() != 1 || fixture(t, "select count(*) from app.messages where sender_kind='bot' and body='425'") != fmt.Sprint(i+1) {
				t.Fatal("wrong result")
			}
			if got := fixture(t, `select count(distinct r.id),count(distinct r.root_id),count(*) filter(where r.state='yielded'),
 t.checkpoint#>>'{limits,steps_used}',t.checkpoint->>'observation_through',t.wait_generation from run.tasks t join run.runs r on r.task_id=t.id where `+id+` group by t.id`); got != "2|1|1|3|1|1" {
				t.Fatal("resume", got)
			}
			if fixture(t, `select count(*) from run.events e join run.tasks t on t.id=e.task_id where `+id+` and e.kind in ('operation_observation','task_resume') and e.state='done'`) != "2" {
				t.Fatal("observation and ack")
			}
			pool := runtimePool(t)
			f := strings.Split(fixture(t, "select f.id,f.continuation_state->>'owner',f.external_ref from run.effects f join run.tasks t on t.id=f.task_id where "+id+" and f.state='succeeded' and f.external_ref is not null"), "|")
			var changed bool
			check(t, pool.QueryRow(t.Context(), "select run.complete_task($1,$2,1,$3,'succeeded',425)", f[0], f[1], f[2]).Scan(&changed))
			if changed {
				t.Fatal("completion replayed")
			}
			if _, e := pool.Exec(t.Context(), "select run.complete_task($1,$2,2,$3,'succeeded',425)", f[0], f[1], f[2]); e == nil {
				t.Fatal("wrong generation")
			}

		})
	}
	checkTaskLimits(t)
}

func runtimePool(t *testing.T) *pgxpool.Pool {
	d, e := runtime.ReadDevConfig("../../deploy/dev.toml")
	check(t, e)
	cc, e := d.Database.Connection("hisuda_runtime")
	check(t, e)
	p, e := pgxpool.NewWithConfig(t.Context(), cc)
	check(t, e)
	t.Cleanup(p.Close)
	return p
}

func checkTaskLimits(t *testing.T) {
	for _, n := range []int{22, 23, 3} {
		t.Run(fmt.Sprintf("attempts_%d", n), func(t *testing.T) {
			pool := runtimePool(t)
			started, release := make(chan struct{}, 1), make(chan struct{})
			p := &computation{}
			c, path, bot := setupWork(t, p, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
				if s.OutputMode == "task_act" {
					started <- struct{}{}
					select {
					case <-release:
					case <-t.Context().Done():
					}
				}
				return workReply(s)
			}})
			postText(t, c, path, workQuestion)
			select {
			case <-started:
			case <-time.After(3 * time.Second):
				t.Fatal("not admitted")
			}
			where := "owner_bot_id='" + bot + "'"
			run := strings.Split(fixture(t, "select r.id,r.claim_owner,r.claim_generation from run.runs r join run.tasks t on t.id=r.task_id where "+where+" and r.state='active'"), "|")
			if len(run) != 3 {
				t.Fatal("missing run")
			}
			ctx := t.Context()
			for i := 0; i < n; i++ {
				req := random()[:32]
				op := "tool/" + req + "/attempt"
				args := []any{run[0], run[1], run[2], op}
				var rev, gen int64
				check(t, pool.QueryRow(ctx, `select run.prepare_effect($1,$2,$3,$4,$5,'attempt','{"schema_version":1,"name":"multiply_integers","version":"1"}')`, append(args, req)...).Scan(&rev))
				check(t, pool.QueryRow(ctx, "select run.begin_attempt($1,$2,$3,$4,$5,'{}')", append(args, rev)...).Scan(&gen))
				if gen != 1 {
					t.Fatal("step refused", i)
				}
				state := "succeeded"
				if n == 3 {
					state = "failed"
				}
				_, e := pool.Exec(ctx, `select run.observe_effect($1,$2,$3,$4,$5,$6,$7,'{"schema_version":1,"result":{"code":"tool_timeout"}}')`, append(args, gen, rev+1, state)...)
				check(t, e)
			}
			close(release)
			if n == 22 {
				waitValue(t, "select state from run.tasks where "+where, "succeeded")
			} else {
				reason := "step_limit"
				if n == 3 {
					reason = "repeated_tool_error"
				}
				waitValue(t, "select wait_spec->>'reason' from run.tasks where "+where, reason)
				waitValue(t, "select count(*) from run.runs r join run.tasks t on r.task_id=t.id where "+where+" and r.state='active'", "0")
				if fixture(t, "select count(*) from run.events e join run.tasks t on e.task_id=t.id where "+where+" and e.kind='attention'") != "1" {
					t.Fatal("duplicate attention")
				}
			}
			want := "25|25"
			if n == 3 {
				want = "4|4"
				if p.starts.Load() != 0 {
					t.Fatal("fourth attempt")
				}
			}
			if got := fixture(t, "select steps_used,checkpoint#>>'{limits,steps_used}' from run.root_scopes g join run.tasks t on t.root_id=g.id where "+where); got != want {
				t.Fatal("attempt limits", got)
			}
		})
	}
}
