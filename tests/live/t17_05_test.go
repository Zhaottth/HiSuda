package live

import (
	"encoding/json"
	"fmt"
	"github.com/Zhaottth/HiSuda/internal/host"
	"strings"
	"testing"
	"time"
)

type recording struct {
	ID, Video, Keyframe, Body, Pin, Hash, File, VersionID, SHA256 string
	Frames, Input, Output                                         int
}

func demoRequest(t *testing.T, l *boxLab, id, op string, ep int, saved string, status int) recording {
	t.Helper()
	b, _ := json.Marshal(map[string]any{"version": 1, "action": op, "epoch": ep, "recording": saved, "surface": "X11:18", "seconds": 30})
	var r recording
	read(t, l.c.call(t, "/api/devices/"+id+"/demo", random(), string(b), status), &r)
	return r
}
func TestT1705(t *testing.T) {
	t.Setenv("HISUDA_TEST_DESKTOP_LAB", "practice")
	l := realBox(t, true)
	defer l.destroy(t)
	skillGrant(t, l.bot)
	l.args = append(l.args, "HISUDA_DEMO_MODEL=local:demo")
	l.serve(t, "headless")
	l.c.Timeout = 85 * time.Second
	fixture(t, fmt.Sprintf("update app.grants set actions=actions||array['box.lifecycle','device.view','device.manage','desktop.open','device.control','skills.execute'],revision=revision+1 where constraints->>'bot'='%s'", l.bot))
	l.perform(t, openAction())
	l.perform(t, host.BoxAction{Action: "desktop"})
	id := desktopID(t, l)
	demoRequest(t, l, id, "record", 1, "", 403)
	fixture(t, "update app.grants set actions=actions||array['desktop.record','desktop.learn'],revision=revision+1 where constraints->>'bot'='"+l.bot+"'")
	deskControl(t, l, id, "take", 1, 200)
	r := demoRequest(t, l, id, "record", 2, "", 200)
	demoRequest(t, l, id, "discard", 2, r.ID, 200)
	demoRequest(t, l, id, "save", 2, r.ID, 409)
	r = demoRequest(t, l, id, "record", 2, "", 200)
	f := shot(t, l, id, 2)
	action(t, l, id, host.Desktop{Action: "input", Epoch: 2, Seq: 1, Kind: "click", X: int(f.Events[0]), Y: int(f.Events[1]), Frame: f.Frame}, 200)
	time.Sleep(400 * time.Millisecond)
	preview := demoRequest(t, l, id, "preview", 2, r.ID, 200)
	if len(preview.Video) < 100 || preview.Frames < 2 {
		t.Fatal("missing recording")
	}
	s := demoRequest(t, l, id, "save", 2, r.ID, 200)
	if s.VersionID == "" {
		t.Fatal("missing version")
	}
	t.Log("formal", s.VersionID, s.SHA256, preview.Frames)
	draft := demoRequest(t, l, id, "learn", 2, r.ID, 200)
	if draft.Pin == "" || !strings.Contains(strings.ToLower(draft.Body), "blue") {
		t.Fatal("unverified draft")
	}
	t.Log("draft", draft.Pin, fixture(t, "select usage_receipt::text from app.demonstrations where id='"+r.ID+"'"))
	demoRequest(t, l, id, "learn", 2, r.ID, 409)
	deskControl(t, l, id, "return", 2, 200)
	l.destroy(t)
	l.perform(t, openAction())
	doc := strings.Split(draft.Pin, "@")[0]
	l.c.expect(t, skillsPath+"/"+doc+"/actions", random(), `{"version":1,"action":"enable","expected_revision":1,"number":1}`, 403)
	stopCheck(t, "select count(*) from app.sky_sessions", "0")
	pack := fixture(t, "select package_id from app.document_versions where document_id='"+doc+"'")
	fixture(t, fmt.Sprintf(`update app.grants set constraints=constraints||'{"script_pins":["%s"],"script_env":"python3-stdlib"}',revision=revision+1 where constraints->>'bot'='%s'`, draft.Pin, l.bot))
	trial := host.BoxAction{Action: "skill_trial", Path: draft.Pin, SHA: draft.Hash, Version: pack}
	res := l.perform(t, trial)
	out, proc := l.output(t, res.Process.HandleID, "")
	if proc.ExitCode != 0 || strings.TrimSpace(out) != "verified" {
		t.Fatal("trial failed")
	}
	skillView{ID: doc, Revision: 1, Number: 1}.act(t, l.c, "enable")
	t.Log("trial exit", proc.ExitCode, "enabled", doc)
	removeFileVersion(t, l.c, "/api/files/"+s.File+"/versions/1", random(), 200)
	stopCheck(t, "select state from app.documents where id='"+doc+"'", "deleted")
}
