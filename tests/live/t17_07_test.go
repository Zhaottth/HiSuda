package live

import (
	"encoding/json"
	"fmt"
	"github.com/Zhaottth/HiSuda/internal/host"
	"os"
	"slices"
	"strings"
	"testing"
	"time"
)

type skyState struct {
	ID, State, Reason               string
	Epoch, Revision, Used, Reserved int64
}

func TestT1707(t *testing.T) {
	t.Setenv("HISUDA_TEST_DESKTOP_LAB", "practice")
	dynamic := os.Getenv("HISUDA_T1707_TARGET") == "x11"
	l := configuredBox(t, true, func(bot string) {
		if dynamic {
			fixture(t, `update app.grants set actions=actions||array['task.parts'],constraints=constraints||'{"work_tokens":32768,"work_parts":{"goal":"isolated X11","count":2}}',revision=revision+1 where constraints->>'bot'='`+bot+"'")
		}
		fixture(t, "update app.grants set actions=actions||array['device.view','device.manage','desktop.open','device.control','desktop.sky','desktop.trial','desktop.dual_lab'],revision=revision+1 where constraints->>'bot'='"+bot+"'")
	})
	defer l.destroy(t)
	l.perform(t, openAction())
	l.perform(t, host.BoxAction{Action: "desktop"})
	id := desktopID(t, l)
	// 隔离任务只模拟获得运行槽。不得越过业务审批或调用关联工具。
	aid := fixture(t, "select wait_spec->>'approval' from run.tasks where id='"+l.task+"'")
	l.c.expect(t, "/api/approvals/"+aid+"/decision", random(), `{"version":1,"expected_revision":1,"decision":"approve"}`, 200)
	fixture(t, "update run.tasks set state='running',wait_spec=null where id='"+l.task+"' and state in ('ready','waiting')")
	rev := fixture(t, "select revision from run.tasks where id='"+l.task+"'")
	body := fmt.Sprintf(`{"version":1,"device_id":%q,"control_epoch":1,"scope":"control","surface":"X11:18","consent":true,"task_id":%q,"task_revision":%s,"audio":false}`, id, l.task, rev)
	start := func(k, b string, status int) skyState {
		var s skyState
		read(t, l.c.call(t, skyURL, k, b, status), &s)
		return s
	}
	start(random(), body, 403)
	card := `{"enabled":true,"purpose":"skydive","model":"qwen3.8-27b","profile":"skydive.local","price":"isolated","input":1,"output":2,"max_tokens":3072,"session_tokens":10000,"weekly_tokens":15000,"session_seconds":300}`
	if dynamic {
		card = strings.Replace(card, `"session_tokens":10000,"weekly_tokens":15000`, `"session_tokens":32000,"weekly_tokens":64000`, 1)
	}
	publishPlan(t, "sky-local", 1, strings.Replace(pricingPolicy, `{"enabled":false}`, card, 1))
	bindPlan(t, l.bot, "sky-local", 1, "subscription")
	fixture(t, "insert into app.skydive_allowlist(catalog_id,version,enabled) select id,1,true from app.catalog where key='sky-local'")
	start(random(), body, 503)
	l.args = append(l.args, "HISUDA_SKYDIVE=local:sky", "HISUDA_SKYDIVE_TRIAL=x11")
	l.serve(t, "headless")
	start(random(), strings.Replace(body, "true", "false", 1), 403)
	start(random(), strings.Replace(body, `"audio":false`, `"audio":true`, 1), 403)
	// 只改变专库周余量。即使其他权限完整，也应拒绝超额且不留下预占。
	q := " where quota_key='advanced.week' and tenant_id=(select tenant_id from app.bots where id='" + l.bot + "')"
	saved := fixture(t, "select used_units from app.quota_periods"+q)
	fixture(t, "update app.quota_periods set used_units=limit_units"+q)
	start(random(), body, 409)
	stopCheck(t, "select count(*) from app.sky_sessions", "0")
	fixture(t, "update app.quota_periods set used_units="+saved+q)
	start(random(), strings.Replace(body, id, "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", 1), 404)
	k := random()
	s := start(k, body, 202)
	if s.ID == "" || s.Reserved != 3072 || s.Epoch != 2 || start(k, body, 202).ID != s.ID {
		t.Fatal("hold", s)
	}
	start(random(), body, 409)
	t.Log("sky", s)
	other := separate(t, l.c)
	other.register(t, random()[:18]+"@example.invalid", random())
	other.expect(t, skyURL+"/"+s.ID, "", "", 404)
	act := func(action string, rev int64, status int) skyState {
		t.Log("skydive", action, "revision", rev, "expect", status)
		body := fmt.Sprintf(`{"version":1,"action":%q,"revision":%d,"consent":true}`, action, rev)
		if action == "observe" && status == 200 {
			body = strings.Replace(body, `"consent":true`, `"consent":true,"kind":"keyframe"`, 1)
		}
		var v skyState
		read(t, l.c.call(t, skyURL+"/"+s.ID+"/actions", random(), body, status), &v)
		return v
	}
	s = act("pause", 1, 200)
	if s.State != "paused" || s.Reserved != 0 {
		t.Fatal(s)
	}
	act("observe", 1, 409)
	l.c.expect(t, skyURL+"/"+s.ID+"/actions", random(), `{"version":1,"action":"resume","revision":2,"consent":false}`, 409)
	s = act("resume", s.Revision, 200)
	if s.Epoch != 4 || s.Reserved != 3072 {
		t.Fatal(s)
	}
	l.c.Timeout = 85 * time.Second
	path := skyURL + "/" + s.ID + "/actions"
	trial := func(kind string, seq int, key string, status int) trialResult {
		t.Helper()
		b := fmt.Sprintf(`{"version":1,"action":"trial","kind":%q,"seq":%d,"revision":%d,"consent":true}`, kind, seq, s.Revision)
		start := time.Now()
		var result trialResult
		read(t, l.c.call(t, path, key, b, status), &result)
		result.RTT = time.Since(start).Nanoseconds()
		return result
	}
	trial("grid", 8, random(), 409)
	key := random()
	one := trial("single", 0, key, 200)
	if len(one.Events) != 1 {
		t.Fatal("no confirmation")
	}
	trial("single", 0, key, 409)
	if os.Getenv("HISUDA_T1707_BENCH") == "x11" {
		benchDesktop(t, trial)
		for phase := 0; phase < 5; phase++ {
			var rows [][5]int64
			for i := 0; i < 20; i++ {
				key := random()
				b := fmt.Sprintf(`{"version":1,"action":"trial","kind":"interrupt","seq":%d,"revision":%d,"consent":true}`, phase, s.Revision)
				done := make(chan int, 1)
				go func() { done <- decision(t, l.c, path, key, b) }()
				time.Sleep(65 * time.Millisecond)
				started := time.Now()
				if phase == 4 {
					time.Sleep(80 * time.Millisecond)
				}
				s = act("pause", s.Revision, 200)
				elapsed := time.Since(started).Nanoseconds()
				if code := <-done; code != 409 {
					t.Fatal("interrupt", phase, i, code)
				}
				var result trialResult
				data := fixture(t, "select proof::text from app.sky_segments where session_id='"+s.ID+"' and k='"+key+"'")
				check(t, json.Unmarshal([]byte(data), &result))
				e := result.Events[len(result.Events)-1]
				if e[1] < e[0] || e[3] != 0 || ((phase == 1 || phase == 2 || phase == 4) && e[2] < e[0]) {
					t.Fatal("unreleased", e)
				}
				rows = append(rows, [5]int64{e[0], e[1], e[2], e[3], elapsed})
				s = act("resume", s.Revision, 200)
			}
			trace, _ := json.Marshal(map[string]any{"phase": phase, "D": rows})
			t.Log("X11_TRACE", string(trace))
		}
	}
	when := time.Now()
	first := trial("challenge", 0, random(), 200)
	attempts := 1
	if dynamic {
		attempts = 0
		ends := first.Events[0][1] + 60000000000
		request := fmt.Sprintf(`{"version":1,"action":"observe","kind":"target","consent":true,"revision":%d}`, s.Revision)
		for {
			attempts++
			var result trialResult
			read(t, l.c.call(t, path, random(), request, 200), &result)
			if len(result.Events) > 0 && result.Events[0][0] != first.Events[0][1] {
				t.Fatal("target mismatch")
			}
			proof := fixture(t, "select (receipt-'provider'-'request')::text from run.effects where action='skydive' and state='succeeded' order by id desc limit 1")
			trace, _ := json.Marshal(map[string]any{"C": result, "model": json.RawMessage(proof), "presented": first.Events, "ns": time.Since(when).Nanoseconds()})
			t.Log("X11_TRACE", string(trace))
			if len(result.Events) != 1 || result.Events[0][3] != 0 || result.Events[0][2] >= ends {
				break
			}
			first = trial("challenge", 0, random(), 200)
			if first.Events[0][1] >= ends {
				break
			}
		}
	} else {
		act("observe", s.Revision, 200)
	}
	read(t, l.c.call(t, skyURL+"/"+s.ID, "", "", 200), &s)
	t.Log("after", s, fixture(t, "select (receipt-'provider'-'request')::text from run.effects where action='skydive' and state='succeeded' order by id desc limit 1"))
	if s.Used == 0 || s.Reserved != 0 {
		t.Fatal("unsettled", s)
	}
	if !dynamic {
		act("observe", s.Revision, 409)
	}
	fixture(t, "update app.skydive_allowlist set enabled=false where enabled")
	act("observe", s.Revision, 403)
	stopCheck(t, "select count(*) from app.usage where purpose='skydive'", fmt.Sprint(attempts))
	if stop := act("stop", 1, 200); stop.State != "stopped" {
		t.Fatal(stop)
	}
}

type trialResult struct {
	At, Done, RTT int64
	Events        [][4]int64
	Incomplete    string
}

func benchDesktop(t *testing.T, trial func(string, int, string, int) trialResult) {
	t.Helper()
	for round := 0; round < 6; round++ {
		var samples []trialResult
		var elapsed []int64
		for i := 0; i < 200; i++ {
			x := trial("single", 0, random(), 200)
			if len(x.Events) != 1 || x.Events[0][2] <= x.Events[0][1] || x.Events[0][3] != 0 || x.At > x.Events[0][0] {
				t.Fatal("pair", x)
			}
			samples = append(samples, x)
			elapsed = append(elapsed, x.Done-x.At)
		}
		slices.Sort(elapsed)
		var grid []trialResult
		for i := 0; i < 24; i += 8 {
			x := trial("grid", i, random(), 200)
			if len(x.Events) != 8 {
				t.Fatal("segment", x)
			}
			for _, e := range x.Events {
				if e[3] != 0 || e[2] <= e[1] {
					t.Fatal("mismatch", e)
				}
			}
			grid = append(grid, x)
		}
		b := grid[2].Events[7][2] - grid[0].Events[0][1]
		t.Logf("round %d A P50 %.4f P95 %.4f ms B %.2f ms %.2f/s", round, float64(elapsed[99]+elapsed[100])/2e6, float64(elapsed[189])/1e6, float64(b)/1e6, 24e9/float64(b))
		raw, _ := json.Marshal(map[string]any{"round": round, "A": samples, "B": grid})
		t.Log("X11_TRACE", string(raw))
	}
	p := trial("overlap", 0, random(), 200)
	if len(p.Events) != 2 || p.Events[1][1] >= p.Events[0][1] || p.Events[1][2] <= p.Events[0][2] {
		t.Fatal("no overlap", p)
	}
	t.Log("PTR-01", p)
}

// 同一合成身份从已关联的私聊任务进入。只测授权、预占和停止，不调用视觉模型。
func TestDesktopLinkedTask(t *testing.T) {
	l := desktopFixture(t, true, func(bot string) {
		fixture(t, "update app.grants set actions=actions||array['device.view','device.manage','desktop.open','device.control','desktop.sky'],revision=revision+1 where constraints->>'bot'='"+bot+"'")
	}, true)
	defer l.destroy(t)
	l.perform(t, openAction())
	l.perform(t, host.BoxAction{Action: "desktop", Locale: desktopLocale()})
	id := desktopID(t, l)
	aid := fixture(t, "select wait_spec->>'approval' from run.tasks where id='"+l.task+"'")
	l.c.expect(t, "/api/approvals/"+aid+"/decision", random(), `{"version":1,"expected_revision":1,"decision":"approve"}`, 200)
	fixture(t, "update run.tasks set state='running',wait_spec=null where id='"+l.task+"' and state in ('ready','waiting')")
	card := `{"enabled":true,"purpose":"skydive","model":"qwen3.8-27b","profile":"skydive.local","price":"isolated","input":1,"output":2,"max_tokens":3072,"session_tokens":10000,"weekly_tokens":15000,"session_seconds":300}`
	publishPlan(t, "sky-local", 1, strings.Replace(pricingPolicy, `{"enabled":false}`, card, 1))
	bindPlan(t, l.bot, "sky-local", 1, "subscription")
	fixture(t, "insert into app.skydive_allowlist(catalog_id,version,enabled) select id,1,true from app.catalog where key='sky-local'")
	l.args = append(l.args, "HISUDA_SKYDIVE=local:sky")
	webDesktop(t, l, id, "linked")
	stopCheck(t, "select count(*) from app.sky_sessions where state='stopped' and attempts=0 and task='"+l.task+"'", "1")
	stopCheck(t, "select count(*) from app.reservations where limit_snapshot->>'purpose'='skydive' and state<>'released'", "0")
	// 旧版启动指令在创建、运行和停止后均被拒绝，纯观察仍独立核权。
	epoch := fixture(t, "select control_epoch from app.devices where id='"+id+"'")
	rev := fixture(t, "select revision from run.tasks where id='"+l.task+"'")
	body := fmt.Sprintf(`{"version":1,"device_id":%q,"control_epoch":%s,"scope":"control","surface":"X11:18","consent":true,"task_id":%q,"task_revision":%s,"audio":false,"instruction":"打开浏览器"}`, id, epoch, l.task, rev)
	l.c.expect(t, skyURL, random(), strings.Replace(body, "control\"", "view\"", 1), 422)
	l.c.expect(t, skyURL, random(), strings.Replace(body, "打开浏览器", "打开终端并执行命令", 1), 422)
	l.c.expect(t, skyURL, random(), body, 422)
	body = strings.Replace(body, `,"instruction":"打开浏览器"`, "", 1)
	var session skyState
	read(t, l.c.call(t, skyURL, random(), body, 202), &session)
	url := skyURL + "/" + session.ID + "/actions"
	l.c.expect(t, url, random(), `{"version":1,"action":"run","revision":1,"instruction":"打开终端","consent":true}`, 422)
	l.c.expect(t, url, random(), `{"version":1,"action":"observe","revision":1,"consent":false,"instruction":"查看画面"}`, 422)
	l.c.expect(t, url, random(), `{"version":1,"action":"stop","revision":1,"consent":false}`, 200)
	l.c.expect(t, url, random(), `{"version":1,"action":"run","revision":1,"instruction":"打开浏览器","consent":true}`, 422)
	stopCheck(t, "select coalesce(sum(attempts),0) from app.sky_sessions", "0")
	stopCheck(t, "select count(*) from app.reservations where limit_snapshot->>'purpose'='skydive' and state<>'released'", "0")
}
