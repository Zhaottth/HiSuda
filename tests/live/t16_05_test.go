package live

import (
	"crypto/sha256"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/Zhaottth/HiSuda/internal/host"
)

func TestT1605(t *testing.T) {
	t.Run("stdio", testBoxStdio)
	t.Run("skill_scripts", testSkillScripts)
	t.Run("box_exec_files", func(t *testing.T) {
		l := realBox(t, true)
		input := []byte("12,18,24,30\n")
		inputSum := fmt.Sprintf("%x", sha256.Sum256(input))
		output := []byte(`{"sum": 84, "count": 4, "mean": 21.0}`)
		outputSum := fmt.Sprintf("%x", sha256.Sum256(output))
		upload := beginUpload(t, l.c, input, "numbers.csv", "")
		filePartRequest(t, l.c, upload, 0, input, 200)
		finishUpload(t, l.c, upload, true)
		first := l.perform(t, openAction())
		defer l.destroy(t)
		mount := host.BoxAction{Action: "mount", Path: "input/numbers.csv", Version: upload.ID, SHA: inputSum}
		save := host.BoxAction{Action: "save", Path: "output/summary.json"}
		deny := func(a host.BoxAction, status int) {
			t.Helper()
			l.c.expect(t, "/api/boxes", random(), actionBody(l.bot, l.bind(a)), status)
		}
		for _, bad := range []string{"../outside", "/outside", "a/../../b", "a/../b", "input\\wrong"} {
			for _, a := range []host.BoxAction{mount, save} {
				a.Path = bad
				deny(a, 422)
			}
		}
		mismatch := mount
		mismatch.SHA = outputSum
		deny(mismatch, 404)
		// 两个真实登录。另一账户也有自身文件和 Box 权限，不能借用本账户版本。
		other := separate(t, l.c)
		bot := fileLogin(t, other)
		boxGrant(t, bot)
		other.expect(t, "/api/boxes", random(), actionBody(bot, l.bind(mount)), 404)
		other.expect(t, "/api/boxes", random(), actionBody(l.bot, l.bind(save)), 404)
		if fixture(t, "select count(*) from run.effects where action='box' and args_ref#>>'{request,action}' in ('save','mount')") != "0" {
			t.Fatal("unauthorized effect created")
		}
		if r := l.perform(t, mount); r.SHA != inputSum || r.Version != upload.ID {
			t.Fatal("input digest")
		}
		const transform = `python3 -c 'import csv, hashlib, json, os; os.makedirs("output",exist_ok=True); vals=[int(x) for row in csv.reader(open("input/numbers.csv")) for x in row]; out=json.dumps({"sum":sum(vals),"count":len(vals),"mean":sum(vals)/len(vals)}).encode(); open("output/summary.json","wb").write(out); print(hashlib.sha256(out).hexdigest())'`
		if strings.TrimSpace(l.shell(t, transform, 0)) != outputSum {
			t.Fatal("calculation or conversion")
		}
		l.shell(t, "ln -s summary.json output/link", 0)
		link := save
		link.Path = "output/link"
		if r := l.await(t, l.submit(t, random(), link)); r.State != "failed" || r.Result.Reason != "guest_rejected" {
			t.Fatal("link not rejected")
		}
		// 合成不可交付的零字节内容。拒绝发生在创建正式文件记录之前。
		l.shell(t, "python3 -c 'open(\"output/rejected.bin\",\"wb\").write(bytes(32))'", 0)
		bad := save
		bad.Path = "output/rejected.bin"
		if r := l.await(t, l.submit(t, random(), bad)); r.State != "failed" || r.Result.Reason != "output_rejected" {
			t.Fatal("unsafe output")
		}
		if fixture(t, "select count(*) from app.files where name='rejected.bin'") != "0" {
			t.Fatal("invalid formal output")
		}
		key := random()
		id := l.submit(t, key, save)
		status := l.await(t, id)
		if status.State != "succeeded" || l.submit(t, key, save) != id {
			t.Fatalf("formal save %s %s", status.State, status.Result.Reason)
		}
		formal := status.Result
		work := save
		work.Task = l.task
		mid := l.perform(t, work)
		if mid.Class != "intermediate" || formal.Class != "formal" || formal.Version == mid.Version || formal.SHA != outputSum || mid.SHA != outputSum {
			t.Fatal("invalid classifications or digests")
		}
		p := l.perform(t, host.BoxAction{Action: "shell", Command: "printf partial > output/temp; echo READY; sleep 30"}).Process
		if p == nil {
			t.Fatal("no process")
		}
		if out, _ := l.output(t, p.HandleID, "READY"); !strings.Contains(out, "READY") {
			t.Fatal("no cancellation fixture")
		}
		l.kill(t, p.HandleID)
		l.destroy(t)
		deny(host.BoxAction{Action: "save", Box: first.Box, Generation: first.Generation, Path: "output/summary.json"}, 409)
		// 核实源卷独立，原机已离线。中间产物不能通过正式库分享。
		for _, v := range []string{formal.Version, mid.Version} {
			b, err := os.ReadFile(filepath.Join(l.volume, v))
			check(t, err)
			if string(b) != string(output) {
				t.Fatal("persisted bytes")
			}
			other.expect(t, uploads+"/"+v, "", "", 404)
		}
		fileID := fixture(t, "select file_id from app.file_versions where id='"+formal.Version+"'")
		path := "/api/files/" + fileID + "/versions/1"
		got := readFile(t, l.c, path, fileTicket(t, l.c, path, "download"), "download", "", 200)
		if sha256.Sum256(got) != sha256.Sum256(output) {
			t.Fatal("offline formal download")
		}
		next := l.perform(t, openAction())
		if !next.Created || next.Box != first.Box || next.Generation != first.Generation+1 {
			t.Fatal("replacement generation")
		}
		l.shell(t, "test ! -e output/temp && test ! -e output/summary.json && test ! -e input/numbers.csv", 0)
		restore := host.BoxAction{Action: "mount", Path: "restore/formal", Version: formal.Version, SHA: outputSum}
		task := host.BoxAction{Action: "mount", Path: "restore/intermediate", Version: mid.Version, SHA: outputSum, Task: l.task}
		wrong := task
		wrong.Task = ""
		deny(wrong, 404)
		l.perform(t, restore)
		l.perform(t, task)
		actual := l.shell(t, "sha256sum restore/formal restore/intermediate", 0)
		if actual != outputSum+"  restore/formal\n"+outputSum+"  restore/intermediate\n" {
			t.Fatal("remount digest mismatch")
		}
		t.Logf("generation=%d->%d input=%s formal=%s intermediate=%s", first.Generation, next.Generation, inputSum, formal.SHA, mid.SHA)
		l.perform(t, mount)
		removeFileVersion(t, l.c, "/api/files/"+upload.File+"/versions/1", random(), 200)
		deny(mount, 404)
		deny(host.BoxAction{Action: "shell", Command: "true"}, 403)
		fixture(t, "update app.grants set revision=revision+1 where tenant_id=(select tenant_id from app.bots where id='"+l.bot+"')")
		deny(task, 404)
		// 不运行读取命令，直接验证旧工作区已不可获新的执行权。
		deny(host.BoxAction{Action: "shell", Command: "true"}, 403)
	})
}

func testSkillScripts(t *testing.T) {
	l := realBox(t, true)
	skillGrant(t, l.bot)
	const code = "import os, statistics\nassert os.getuid()==1000\nassert not os.path.exists('/mnt/c') and not os.path.exists('/run/hs210-review')\nassert not any(k.startswith('HISUDA_') for k in os.environ)\nprint(statistics.mean([10,20,30]))\n"
	pack := skillZIP(t, "SKILL.md", packageMD, "scripts/run.py", code)
	u, sum := uploadPackage(t, l.c, pack)
	var s skillView
	read(t, l.c.call(t, skillsPath+"/import", random(), packageRequest(u.ID, sum), 200), &s)
	fixture(t, `update app.grants set actions=actions||array['skills.execute'],revision=revision+1 where constraints->>'bot'='`+l.bot+`'`)
	built := skillRequest(t, l.c, skillsPath+"/discover", random(), map[string]any{"version": 1, "name": "box-sum"}).Items
	if len(built) != 1 {
		t.Fatal("builtin")
	}
	b := built[0]
	run := func(action string, v skillView, version string) host.BoxAction {
		return host.BoxAction{Action: action, Path: v.Pin, SHA: v.Hash, Version: version}
	}
	a := run("skill_trial", s, u.ID)
	l.perform(t, openAction())
	defer l.destroy(t)
	deny := func(a host.BoxAction) { l.c.expect(t, "/api/boxes", random(), actionBody(l.bot, l.bind(a)), 403) }
	deny(a)
	fixture(t, fmt.Sprintf(`update app.grants set constraints=constraints||'{"script_pins":["%s","%s"],"script_env":"python3-stdlib"}',revision=revision+1 where constraints->>'bot'='%s'`, s.Pin, b.Pin, l.bot))
	other := separate(t, l.c)
	boxGrant(t, fileLogin(t, other))
	other.expect(t, "/api/boxes", random(), actionBody(l.bot, l.bind(a)), 404)
	wrong := a
	wrong.SHA = sum
	deny(wrong)
	deny(run("skill_run", s, u.ID))
	exec := func(a host.BoxAction, want string) {
		k := random()
		id := l.submit(t, k, a)
		r := l.await(t, id)
		if r.State != "succeeded" || r.Result.Process == nil || r.Result.SHA != a.SHA || l.submit(t, k, a) != id {
			t.Fatalf("script %s %s", r.State, r.Result.Reason)
		}
		out, p := l.output(t, r.Result.Process.HandleID, "")
		if !p.Exited || p.ExitCode != 0 || strings.TrimSpace(out) != want {
			t.Fatalf("script exit=%d bytes=%d", p.ExitCode, len(out))
		}
		t.Logf("effect=%s pin=%s hash=%s output=%s", id, a.Path, a.SHA, want)
	}
	exec(a, "20")
	s = s.act(t, l.c, "enable")
	exec(run("skill_run", s, u.ID), "20")
	exec(run("skill_run", b, ""), "42")
	l.destroy(t)
	l.perform(t, openAction())
	exec(run("skill_run", s, u.ID), "20")
	removeFileVersion(t, l.c, "/api/files/"+u.File+"/versions/1", random(), 200)
	deny(run("skill_run", s, u.ID))
	deny(host.BoxAction{Action: "shell", Command: "true"})
}

func testBoxStdio(t *testing.T) {
	l := realBox(t, false)
	l.perform(t, openAction())
	defer l.destroy(t)
	query := host.BoxAction{Action: "stdio", Input: "hello"}
	l.c.expect(t, "/api/boxes", random(), actionBody(l.bot, l.bind(query)), 403)
	fixture(t, `update app.grants set actions=actions||array['box.stdio'],revision=revision+1 where tenant_id=(select tenant_id from app.bots where id='`+l.bot+`')`)
	other := separate(t, l.c)
	b := fileLogin(t, other)
	boxGrant(t, b)
	other.expect(t, "/api/boxes", random(), actionBody(l.bot, l.bind(query)), 404)
	bad := query
	bad.Command = "exec /bin/sh"
	l.c.expect(t, "/api/boxes", random(), actionBody(l.bot, l.bind(bad)), 422)
	for _, item := range []struct {
		text string
		ms   int
		want string
	}{{"hello", 0, "HELLO"}, {"cancel", 0, "CANCEL"}, {"slow", 600, "cancelled"}} {
		input := item.text
		query.Input, query.CancelAfterMS = input, item.ms
		k := random()
		id := l.submit(t, k, query)
		r := l.await(t, id)
		if l.submit(t, k, query) != id || r.State != "succeeded" || len(r.Result.SHA) != 64 || r.Result.Class != item.want {
			t.Fatalf("stdio %s %s reason=%s", input, r.State, r.Result.Reason)
		}
		t.Logf("effect=%s schema=%s result=%s", id, r.Result.SHA, r.Result.Class)
	}
	l.shell(t, `python3 -I -c 'import glob; assert not any(open(x,"rb").read().startswith(b"/usr/local/bin/python3\x00-I\x00-u\x00-c") for x in glob.glob("/proc/[0-9]*/cmdline"))'`, 0)
}
