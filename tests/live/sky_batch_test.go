package live

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/desktop"
	"github.com/Zhaottth/HiSuda/internal/host"
	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
)

// 只在显式选择离线清单包时运行。实调使用独立的本机传输器，不接触密钥。
func TestSkyBatch(t *testing.T) {
	if os.Getenv("HISUDA_TEST_CHECKLIST") != "1" {
		t.Skip("requires isolated Chrome checklist bundle")
	}
	main := controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		return decisionReply(s, `{"task_description":"把这 8 项全部勾选","actions":[{"op":"start","mode":"computer"}],"reply":"收到"}`)
	}}
	stop := os.Getenv("HISUDA_TEST_STOP") == "3"
	review := os.Getenv("HISUDA_TEST_REVIEW") == "1"
	var calls atomic.Int32
	split := os.Getenv("HISUDA_TEST_SEGMENTS") == "2"
	human := os.Getenv("HISUDA_TEST_TAKE") == "1"
	entered := make(chan struct{}, 1)
	expected := int32(1)
	if split {
		expected = 2
	}
	vision := providers.DesktopVision{Sky: func(ctx context.Context, s runtime.ModelSpec, raw []byte) ([]byte, error) {
		if calls.Add(1) > expected || s.Purpose != "skydive" || !runtime.ComputerCurrent(ctx) || len(s.Observation.Targets) != 8 || len(s.ToolSpecs) != 1 {
			return nil, errors.New("route")
		}
		t.Log("visible controls", len(s.Observation.Targets))
		if human {
			entered <- struct{}{}
			<-ctx.Done()
			return nil, ctx.Err()
		}
		if os.Getenv("HISUDA_TEST_SKY_LIVE") == "T17.07" {
			packet, _ := json.Marshal(map[string]any{"Purpose": "skydive", "Ref": "tencent:sky", "Live": "T17.07", "Body": json.RawMessage(raw)})
			cmd := exec.CommandContext(ctx, os.Getenv("HISUDA_TEST_SKY_BRIDGE"))
			cmd.Stdin = bytes.NewReader(packet)
			cmd.WaitDelay = time.Second
			body, e := cmd.Output()
			code, payload, ok := bytes.Cut(body, []byte("\n"))
			if e != nil || !ok || string(code) != "200" {
				return nil, errors.New("transport unconfirmed")
			}
			t.Log("Tencent hy4-flash HTTP 200")
			return payload, nil
		}
		t.Log("simulated provider, real X11")
		b := desktop.Batch{FrameID: s.Observation.FrameID}
		for _, v := range s.Observation.Targets {
			if split && v.Checked {
				continue
			}
			if v.Role != "checkbox" || v.Checked {
				return nil, errors.New("unexpected control")
			}
			b.Actions = append(b.Actions, desktop.Action{Target: v.ID, Kind: "click"})
		}
		if split {
			if s.Observation.Sequence == 1 {
				b.More = true
				b.Actions = b.Actions[:4]
			} else if len(b.Actions) != 4 {
				return nil, errors.New("obsolete controls")
			}
		}
		if review {
			b.Actions[7].Kind = "submit"
		}
		args, _ := json.Marshal(b)
		return []byte(fmt.Sprintf(`{"id":"%s","choices":[{"finish_reason":"tool_calls","message":{"tool_calls":[{"id":"batch","type":"function","function":{"name":"action_batch","arguments":%q}}]}}],"usage":{"prompt_tokens":2100,"completion_tokens":120}}`, s.RequestID, args)), nil
	}}
	web, e := filepath.Abs("../../web/dist")
	check(t, e)
	t.Setenv("HISUDA_WEB_ROOT", web)
	t.Setenv("HISUDA_SKYDIVE", "tencent:sky")
	t.Setenv("HISUDA_SKYDIVE_FAST", "isolated")
	l, path := computerLab(t, main, vision)
	defer closeComputerLab(t, l)
	fixture(t, "update app.grants set actions=actions||array['desktop.sky'],revision=revision+1 where constraints->>'bot'='"+l.bot+"'")
	card := `{"enabled":true,"purpose":"skydive","model":"hy4-flash","profile":"skydive.hunyuan","price":"isolated","input":1,"output":2,"max_tokens":6144,"session_tokens":24000,"weekly_tokens":64000,"session_seconds":180}`
	publishPlan(t, "sky-batch", 1, strings.Replace(pricingPolicy, `{"enabled":false}`, card, 1))
	bindPlan(t, l.bot, "sky-batch", 1, "subscription")
	fixture(t, "insert into app.skydive_allowlist(catalog_id,version,enabled) select id,1,true from app.catalog where key='sky-batch'")
	l.perform(t, openAction())
	l.perform(t, host.BoxAction{Action: "desktop", Locale: "zh-CN"})
	id := desktopID(t, l)
	deskControl(t, l, id, "take", 1, 200)
	f := shot(t, l, id, 2)
	action(t, l, id, host.Desktop{Action: "input", Epoch: 2, Kind: "key", Key: 65475, Seq: 1, Frame: f.Frame}, 200)
	deskControl(t, l, id, "return", 2, 200)
	time.Sleep(3 * time.Second)
	before := shot(t, l, id, 3)
	t.Log("Chrome bytes", len(before.PNG))
	if dest := os.Getenv("HISUDA_TEST_SCREEN"); dest != "" {
		check(t, os.WriteFile(dest, before.PNG, 0600))
	}
	speed := os.Getenv("HISUDA_TEST_PACE")
	if speed == "" {
		speed = "fast"
	}
	body := fmt.Sprintf(`{"version":1,"device_id":%q,"control_epoch":3,"speed":%q,"scope":"control","surface":"X11:18","audio":false,"consent":true}`, id, speed)
	l.c.expect(t, skyURL, random(), strings.Replace(body, "true", "false", 1), 403)
	l.c.expect(t, skyURL, random(), strings.Replace(body, speed, "turbo", 1), 403)
	l.c.expect(t, skyURL, random(), strings.Replace(body, `"control_epoch":3`, `"control_epoch":2`, 1), 403)
	var budget struct{ Skydive struct{ Keyframe, Fast bool } }
	read(t, l.c.call(t, "/api/billing/entitlements", "", "", 200), &budget)
	if !budget.Skydive.Keyframe || !budget.Skydive.Fast {
		t.Fatal("capability gate")
	}
	if os.Getenv("HISUDA_TEST_SKY_UI") == "1" {
		u, err := url.Parse(l.c.url)
		check(t, err)
		var cookies []map[string]any
		for _, k := range l.c.Jar.Cookies(u) {
			cookies = append(cookies, map[string]any{"url": l.c.url, "name": k.Name, "value": k.Value, "secure": true, "httpOnly": true})
		}
		data, _ := json.Marshal(cookies)
		cmd := exec.Command("/mnt/c/Program Files/nodejs/node.exe", "../tests/e2e/desktop.cjs", "skyspeed", "zh-CN")
		cmd.Dir = "../../web"
		cmd.Stdin = bytes.NewReader(data)
		out, err := cmd.CombinedOutput()
		t.Log(string(out))
		check(t, err)
		if calls.Load() != 0 || fixture(t, "select count(*) from app.sky_requests where device='"+id+"' and cancelled") != "1" {
			t.Fatal("menu consent")
		}
	}
	var s skyState
	key := random()
	read(t, l.c.call(t, skyURL, key, body, 202), &s)
	var prior skyState
	read(t, l.c.call(t, skyURL, key, body, 202), &prior)
	if prior.ID != s.ID {
		t.Fatal("arm replay")
	}
	l.c.expect(t, skyURL+"/"+s.ID+"/actions", random(), `{"version":1,"action":"observe","revision":1,"consent":true,"kind":"continuous"}`, 403)
	if s.State != "armed" || s.Used != 0 || s.Reserved != 0 {
		t.Fatal("preauth")
	}
	if os.Getenv("HISUDA_TEST_IDLE") == "1" {
		start := time.Now()
		time.Sleep(10 * time.Second)
		read(t, l.c.call(t, skyURL+"/"+s.ID, "", "", 200), &s)
		if calls.Load() != 0 || s.Used != 0 || s.Reserved != 0 || s.State != "armed" || shot(t, l, id, 3).Frame != before.Frame {
			t.Fatal("idle")
		}
		t.Log("idle", time.Since(start), "frames", calls.Load(), "tokens", s.Used)
	}
	src := postText(t, l.c, path, "把这 8 项全部勾选")
	root := fixture(t, "select origin from app.dm_inputs where source_id='"+src.ID+"'")
	q := " where root_id='" + root + "'"
	if human {
		select {
		case <-entered:
		case <-time.After(18 * time.Second):
			t.Fatal("dispatch timeout")
		}
		start := time.Now()
		deskControl(t, l, id, "take", 4, 200)
		t.Log("take", time.Since(start))
		deskControl(t, l, id, "return", 5, 200)
		time.Sleep(1500 * time.Millisecond)
		if shot(t, l, id, 6).Frame != before.Frame || calls.Load() != 1 || fixture(t, "select count(*) from app.sky_batches where session_id='"+s.ID+"'") != "0" {
			t.Fatal("post-take input")
		}
		return
	}
	want := "succeeded"
	if stop || review {
		want = "waiting"
	}
	for i := 0; i < 65; i++ {
		time.Sleep(300 * time.Millisecond)
		if fixture(t, "select count(*) from run.tasks"+q+" and kind='work' and state='"+want+"'") == "1" {
			break
		}
		if i > 10 && fixture(t, "select count(*) from run.runs"+q+" and mode='work' and state in ('failed','waiting','cancelled','interrupted')") != "0" {
			break
		}
	}
	proof := fixture(t, "select jsonb_build_object('inference_ms',receipt->'inference_ms','batch',receipt->'batch','usage',receipt->'usage','approval',receipt->'approval_required') from run.effects"+q+" and args_ref#>>'{spec,Purpose}'='skydive'")
	t.Log("PROOF", proof)
	read(t, l.c.call(t, skyURL+"/"+s.ID, "", "", 200), &s)
	t.Log("session", s.State, "charged", s.Used, "held", s.Reserved)
	if review {
		var view struct {
			Review   string
			Revision int64
		}
		read(t, l.c.call(t, skyURL+"/"+s.ID, "", "", 200), &view)
		if fixture(t, "select count(*) from run.tasks"+q+" and kind='work' and state='waiting' and wait_spec->>'reason'='verification_required'") != "1" {
			t.Fatal("review delivery")
		}
		if view.Review != "pending" || fixture(t, "select count(*) from app.sky_batches where session_id='"+s.ID+"'") != "0" || shot(t, l, id, 5).Frame != before.Frame {
			t.Fatal("review not fenced", view)
		}
		choice := fmt.Sprintf(`{"version":1,"action":"declined","revision":%d}`, view.Revision)
		read(t, l.c.call(t, skyURL+"/"+s.ID+"/actions", random(), choice, 200), &view)
		if view.Review != "declined" {
			t.Fatal(view)
		}
		return
	}
	if split {
		if calls.Load() != 2 || s.Used != 4440 || s.Reserved != 0 || fixture(t, "select count(distinct frame) from app.sky_batches where session_id='"+s.ID+"'") != "2" || fixture(t, "select count(*) from run.effects f,jsonb_array_elements(f.receipt#>'{batch,items}') i"+q+" and i->>'status'='confirmed'") != "8" || fixture(t, "select count(*) from run.tasks"+q+" and kind='work' and state='succeeded'") != "1" {
			t.Fatal("two-frame delivery")
		}
		return
	}
	var result struct{ Batch desktop.Report }
	if json.Unmarshal([]byte(proof), &result) != nil || len(result.Batch.Items) != 8 || !result.Batch.Released || calls.Load() != 1 || s.Used <= 0 || s.Reserved != 0 || s.State != "stopped" || fixture(t, "select count(*) from app.reservations"+q+" and limit_snapshot->>'purpose'='work'") != "0" {
		t.Fatal("batch", fixture(t, "select string_agg(action||':'||state,',') from run.effects"+q), fixture(t, "select string_agg(mode||':'||state,',') from run.runs"+q), fixture(t, "select string_agg(kind||':'||state,',') from run.tasks"+q))
	}

	for i, r := range result.Batch.Items {
		want := "confirmed"
		if stop && i >= 3 {
			want = "aborted"
		}
		if r.Status != want {
			t.Fatal("incomplete", r.Status)
		}
	}
	if fixture(t, "select count(*) from run.tasks"+q+" and kind='work' and state='"+want+"'") != "1" {
		t.Fatal("delivery")
	}
	time.Sleep(650 * time.Millisecond)
	after := shot(t, l, id, 5)
	if before.Frame == after.Frame {
		t.Fatal("no visible change")
	}
	time.Sleep(time.Second)
	if shot(t, l, id, 5).Frame != after.Frame || calls.Load() != 1 {
		t.Fatal("late input")
	}
	if dest := os.Getenv("HISUDA_TEST_SCREEN"); dest != "" {
		check(t, os.WriteFile(dest+".after.png", after.PNG, 0600))
	}
}
