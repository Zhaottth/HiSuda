package live

import (
	"crypto/sha256"
	"fmt"
	"github.com/Zhaottth/HiSuda/internal/host"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestT1603(t *testing.T) {
	l := configuredBox(t, true, func(bot string) {
		fixture(t, `update app.grants set actions=actions||array['box.lifecycle'],revision=revision+1 where constraints->>'bot'='`+bot+`'`)
	})
	l.perform(t, openAction())
	defer l.destroy(t)
	data := []byte("snapshot reference\n")
	u := beginUpload(t, l.c, data, "snapshot.txt", "")
	filePartRequest(t, l.c, u, 0, data, 200)
	finishUpload(t, l.c, u, true)
	sum := fmt.Sprintf("%x", sha256.Sum256(data))
	l.perform(t, host.BoxAction{Action: "mount", Path: "files/original", Version: u.ID, SHA: sum})
	boot := strings.TrimSpace(l.shell(t, "echo original > note; cat /proc/sys/kernel/random/boot_id", 0))
	var process string
	process = l.perform(t, host.BoxAction{Action: "shell", Command: "echo READY; sleep 60"}).Process.HandleID
	l.output(t, process, "READY")
	l.c.expect(t, "/api/boxes", random(), actionBody(l.bot, l.bind(host.BoxAction{Action: "snapshot"})), 409)
	if l.perform(t, host.BoxAction{Action: "pause"}).Observed != "paused" {
		t.Fatal("pause")
	}
	l.c.expect(t, "/api/boxes", random(), actionBody(l.bot, openAction()), 409)
	l.stop()
	l.restartHost()
	l.serve(t, "headless")
	if l.perform(t, host.BoxAction{Action: "resume"}).Observed != "running" {
		t.Fatal("resume")
	}
	if strings.TrimSpace(l.shell(t, "cat /proc/sys/kernel/random/boot_id", 0)) != boot {
		t.Fatal("pause lost memory")
	}
	l.kill(t, process)
	l.perform(t, host.BoxAction{Action: "hold", Task: l.task})
	q := " from app.box_waits where box_id='" + l.box + "'"
	stopCheck(t, "select count(*)"+q+" and expires_at=last_input+interval '15 minutes' and wait_generation>0", "1")
	due := fixture(t, "select expires_at"+q)
	l.perform(t, host.BoxAction{Action: "probe"})
	stopCheck(t, "select expires_at"+q, due)
	// 专库前移等待时钟，保留任务期限和实例租约，重启后按原事件触发。
	l.stop()
	fixture(t, "update app.box_waits set expires_at=expires_at-interval '16 minutes',last_input=last_input-interval '16 minutes'")
	l.serve(t, "headless")
	waitValue(t, "select observed_state from app.boxes where id='"+l.box+"'", "paused")
	stopCheck(t, "select state from run.tasks where id='"+l.task+"'", "waiting")
	l.perform(t, host.BoxAction{Action: "resume"})
	t.Log("15m hold, probe unchanged, overdue after restart, task waiting")
	cp := l.perform(t, host.BoxAction{Action: "snapshot"})
	if cp.Class != "fs-only" || cp.Version == "" || len(cp.SHA) != 64 {
		t.Fatal("snapshot")
	}
	t.Logf("snapshot=%s hash=%s", cp.Version, cp.SHA)
	branch := func(action string, cp boxReceipt) host.BoxAction {
		return host.BoxAction{Action: action, Version: cp.Version, SHA: cp.SHA}
	}
	clone := l.perform(t, branch("clone", cp))
	fork := l.perform(t, branch("fork", clone))
	if clone.Version == cp.Version || fork.Version == clone.Version {
		t.Fatal("offline forks")
	}
	restore := branch("restore", fork)
	bad := restore
	bad.SHA = strings.Repeat("0", 64)
	l.c.expect(t, "/api/boxes", random(), actionBody(l.bot, l.bind(bad)), 404)
	other := separate(t, l.c)
	b := fileLogin(t, other)
	boxGrant(t, b)
	other.expect(t, "/api/boxes", random(), actionBody(l.bot, l.bind(restore)), 404)
	obj := filepath.Join(l.volume, u.ID)
	check(t, os.Rename(obj, obj+".missing"))
	if r := l.await(t, l.submit(t, random(), restore)); r.State != "failed" || r.Result.Reason != "source_unavailable" {
		t.Fatal("missing block")
	}
	check(t, os.Rename(obj+".missing", obj))
	check(t, os.WriteFile(obj, []byte("changed\n"), 0600))
	if r := l.await(t, l.submit(t, random(), restore)); r.State != "failed" || r.Result.Reason != "source_unavailable" {
		t.Fatal("corrupt source")
	}
	check(t, os.WriteFile(obj, data, 0600))
	cpPath := filepath.Join(l.state, "snapshot."+fork.Version)
	check(t, os.Rename(cpPath, cpPath+".missing"))
	if r := l.await(t, l.submit(t, random(), restore)); r.State != "failed" || r.Result.Reason != "guest_rejected" {
		t.Fatal("missing host checkpoint")
	}
	check(t, os.Rename(cpPath+".missing", cpPath))
	l.serve(t, "drain")
	l.c.expect(t, "/api/boxes", random(), actionBody(l.bot, l.bind(restore)), 503)
	l.serve(t, "headless")
	l.shell(t, "echo newer > note", 0)
	replace := func(a host.BoxAction) {
		t.Helper()
		stale := l.bind(host.BoxAction{Action: "probe"})
		id := l.submit(t, random(), a)
		s := l.await(t, id)
		if s.State != "succeeded" || s.Result.Generation != l.gen+1 || s.Result.Box != l.box {
			t.Fatalf("replace %s state=%s reason=%s", a.Action, s.State, s.Result.Reason)
		}
		l.gen = s.Result.Generation
		if s.Result.BeforeBoot != boot || s.Result.AfterBoot == boot {
			t.Fatal("boot evidence")
		}
		l.c.expect(t, "/api/boxes", random(), actionBody(l.bot, stale), 409)
		next := strings.TrimSpace(l.shell(t, "cat /proc/sys/kernel/random/boot_id", 0))
		if next == boot || len(next) != 36 || next != s.Result.AfterBoot {
			t.Fatal("cold boot")
		}
		t.Logf("action=%s effect=%s generation=%d boot=%s", a.Action, id, l.gen, next)
		boot = next
		stopCheck(t, "select count(*) from app.resource_reservations where resource_kind='box_instance' and state='active'", "1")
	}
	fixture(t, "update app.boxes set traffic_credential_id=uuidv7() where id='"+l.box+"'")
	replace(restore)
	stopCheck(t, "select count(*) from app.boxes where input_hold or traffic_credential_id is not null", "0")
	if l.shell(t, "cat note; sha256sum files/original", 0) != "original\n"+sum+"  files/original\n" {
		t.Fatal("restore disk")
	}
	l.shell(t, "echo restart > note", 0)
	replace(host.BoxAction{Action: "restart"})
	if l.shell(t, "cat note", 0) != "restart\n" {
		t.Fatal("restart disk")
	}
	live := l.perform(t, host.BoxAction{Action: "shell", Command: "echo RUNNING; sleep 45"}).Process
	l.output(t, live.HandleID, "RUNNING")
	replace(host.BoxAction{Action: "force_restart"})
	l.c.expect(t, "/api/boxes", random(), actionBody(l.bot, l.bind(host.BoxAction{Action: "poll", Handle: live.HandleID})), 403)
	if l.shell(t, "cat note", 0) != "restart\n" {
		t.Fatal("forced replacement disk")
	}
	removeFileVersion(t, l.c, "/api/files/"+u.File+"/versions/1", random(), 200)
	l.c.expect(t, "/api/boxes", random(), actionBody(l.bot, l.bind(restore)), 403)
	l.c.expect(t, "/api/boxes", random(), actionBody(l.bot, l.bind(host.BoxAction{Action: "shell", Command: "true"})), 403)
	replace(host.BoxAction{Action: "reset"})
	l.shell(t, "test ! -e note && test ! -e files/original", 0)
	fresh := l.perform(t, host.BoxAction{Action: "snapshot"})
	fixture(t, "update app.grants set revision=revision+1 where constraints->>'bot'='"+l.bot+"'")
	l.c.expect(t, "/api/boxes", random(), actionBody(l.bot, l.bind(branch("restore", fresh))), 403)
	t.Log("clean checkpoint fenced by new grant revision")
}
