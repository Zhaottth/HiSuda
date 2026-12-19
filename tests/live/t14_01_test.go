package live

import (
	"archive/zip"
	"bytes"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io/fs"
	"strings"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

type skillView struct {
	Available                                                          bool
	More                                                               bool
	ID, Name, Scope, Hash, Pin, Body, Resource, State, Source, License string
	Number, Revision                                                   int
	Ambiguous                                                          bool
	Items                                                              []skillView
}

const skillsPath = "/api/skills"
const reviewName = "review-notes"
const reviewPath = "references/checklist.txt"

func ownedSkill(t *testing.T, c client, name string) skillView {
	t.Helper()
	s := skillRequest(t, c, skillsPath, random(), map[string]any{"version": 1, "scope": "bot", "name": name, "description": "Review text", "body": "Local private note", "license": "private"})
	return s.act(t, c, "enable")
}

func testSkillBudget(t *testing.T) {
	c := dmClient(t, controlledDM{}, "publish_complete")
	_, bot := dmSetup(t, c)
	skillGrant(t, bot)
	a := ownedSkill(t, c, "a-skill")
	b := ownedSkill(t, c, "b-skill")
	fixture(t, "update app.grants set constraints=constraints||'{\"skill_tokens\":650}',revision=revision+1 where constraints->>'bot'='"+bot+"'")
	list := skillRequest(t, c, skillsPath, "", nil)
	if !list.More || len(list.Items) != 1 || list.Items[0].ID != a.ID {
		t.Fatal("索引超限或截断无提示")
	}
	t.Logf("budget=650 name=%s", list.Items[0].Name)
	q := map[string]any{"version": 1, "name": b.Name}
	exact := skillRequest(t, c, skillsPath+"/discover", random(), q)
	if len(exact.Items) != 1 || exact.Items[0].Pin != b.Pin || exact.Items[0].Body != "" {
		t.Fatal("目录溢出后精确检索")
	}
	sibling := c.create(t, random()).Bot.ID
	fixture(t, "update app.grants set constraints=constraints||'{\"bot\":\""+sibling+"\"}',revision=revision+1 where constraints->>'bot'='"+bot+"'")
	if len(skillRequest(t, c, skillsPath+"/discover", random(), q).Items) != 0 {
		t.Fatal("同账号跨 Bot 读到目录")
	}
	c.expect(t, skillsPath+"/"+a.ID+"/actions", random(), `{"action":"load_skill","version":1,"number":1,"expected_revision":2}`, 404)
	c.expect(t, skillsPath+"/"+a.ID+"/actions", random(), `{"action":"enable","version":1,"number":1,"expected_revision":2}`, 404)
	stopCheck(t, "select count(*) from run.effects where tenant_id=(select tenant_id from app.bots where id='"+bot+"')", "0")
}

func testSkillRevoke(t *testing.T) {
	started := make(chan runtime.ModelSpec, 1)
	release := make(chan struct{})
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.Purpose != "work" {
			if strings.Contains(fmt.Sprint(s.Messages), "Local private note") {
				t.Error("泄漏给主模型")
			}
			return decisionReply(s, `{"task_description":"校对","actions":[{"op":"start"}],"reply":"已接单。"}`)
		}
		if !strings.Contains(s.Messages[1].Content, "Local private note") || strings.Contains(s.Messages[1].Content, "Verify units") {
			t.Error("未按需读取")
		}
		started <- s
		select {
		case <-release:
		case <-time.After(6 * time.Second):
		}
		return runtime.ModelReply{FinishReason: "stop", Text: "late private answer"}
	}}, "publish_complete")
	path, bot := dmSetup(t, c)
	grantWorker(t, bot, 1)
	skillGrant(t, bot)
	s := ownedSkill(t, c, "private-guide")
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['information.read.skill'],constraints=constraints||'{"work_read":{"kind":"skill","target":"%s"}}',revision=revision+1 where constraints->>'bot'='%s'`, s.Pin, bot))
	src := postText(t, c, path, workerGoal)
	var spec runtime.ModelSpec
	select {
	case spec = <-started:
	case <-time.After(5 * time.Second):
		t.Fatal("无工作调用")
	}
	newer := s.act(t, c, "disable").act(t, c, "enable")
	if newer.Pin == s.Pin {
		t.Fatal("旧 pin 复活")
	}
	waitValue(t, "select count(*) from run.runs where id='"+spec.RunID+"' and state='active'", "0")
	stopCheck(t, "select app.work_allowed('"+spec.RootID+"')", "f")
	stopCheck(t, "select count(*) from run.tasks where root_id='"+spec.RootID+"' and state='cancelled'", "2")
	stopCheck(t, "select count(*) from run.sessions where writer_owner='"+spec.RunID+"'", "0")
	stopCheck(t, "select count(*) from run.effects where originating_run_id='"+spec.RunID+"' and kind='model' and state='unknown' and dispatch_generation=1", "1")
	stopCheck(t, "select count(*) from app.reservations where root_id='"+spec.RootID+"' and state='disputed'", "1")
	// 先确认撤权时尚无回执。迟到用量只允许按原键查证。
	close(release)
	waitValue(t, "select count(*) from run.effects f,jsonb_array_elements(f.dispatch_evidence->'events') e where f.originating_run_id='"+spec.RunID+"' and e->>'phase'='late'", "1")
	stopCheck(t, "select count(*) from run.effects where originating_run_id='"+spec.RunID+"' and kind='model'", "1")
	stopCheck(t, "select count(*) from app.ledger_transactions j join app.usage u on u.id=j.usage_id where u.root_id='"+spec.RootID+"' and u.purpose='work'", "0")
	stopCheck(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and body<>'已接单。'", "0")
	stopCheck(t, "select count(*) from run.effects where root_id='"+spec.RootID+"' and tool_name='skill' and state='succeeded'", "1")
	t.Logf("source=%s root=%s run=%s request=%s", src.ID, spec.RootID, spec.RunID, spec.RequestID)
}

func testSkillVersions(t *testing.T) {
	c := dmClient(t, controlledDM{}, "publish_complete")
	_, bot := dmSetup(t, c)
	skillGrant(t, bot)
	create := func(scope string) skillView {
		key := random()
		data := map[string]any{"version": 1, "name": reviewName, "scope": scope, "description": "Review notes", "body": "private guide", "license": "MIT"}
		s := skillRequest(t, c, skillsPath, key, data)
		if s.ID == "" || s.State != "disabled" || s.Revision != 1 || skillRequest(t, c, skillsPath, key, data).ID != s.ID {
			t.Fatal("重放创建或自动启用")
		}
		data["body"] = "different guide"
		b, _ := json.Marshal(data)
		c.expect(t, skillsPath, key, string(b), 409)
		return s.act(t, c, "enable")
	}
	discover := func() []skillView { return skillRequest(t, c, skillsPath, "", nil).Items }
	c.expect(t, skillsPath, random(), `{"version":1,"scope":"project","name":"sample","description":"ok","body":"test","license":"MIT"}`, 422)
	u := create("user")
	if got := discover(); len(got) != 1 || got[0].ID != u.ID {
		t.Fatal("用户作用域优先级")
	}
	s := create("bot")
	if got := discover(); len(got) != 1 || got[0].ID != s.ID {
		t.Fatal("Bot作用域优先级")
	}
	other := create("bot")
	if got := discover(); len(got) != 2 || !got[0].Ambiguous || !got[1].Ambiguous || got[0].ID == got[1].ID {
		t.Fatal("同层冲突被静默覆盖")
	}
	if other.act(t, c, "load_skill").Body != "private guide" {
		t.Fatal("全名读取")
	}
	other.act(t, c, "disable")
	endpoint := skillsPath + "/" + s.ID
	v := skillRequest(t, c, endpoint+"/versions", random(), map[string]any{"version": 1, "expected_revision": s.Revision, "description": "Updated guide", "body": "second guide", "license": "MIT"})
	if !s.Available || v.Available || v.Number != 2 || v.Hash == s.Hash || discover()[0].Pin != s.Pin {
		t.Fatal("未启用草稿破坏绑定")
	}
	c.expect(t, endpoint+"/actions", random(), `{"version":1,"action":"enable","expected_revision":2,"number":2}`, 409)
	v = v.act(t, c, "enable")
	if v.act(t, c, "export").Body != "second guide" || discover()[0].Pin != v.Pin {
		t.Fatal("显式切换")
	}
	v.Number = 1
	old := v.act(t, c, "load_skill")
	if old.Hash != s.Hash || old.Body != "private guide" {
		t.Fatal("旧版本读取")
	}
	v = v.act(t, c, "rollback")
	if v.Number != 1 || discover()[0].Hash != s.Hash {
		t.Fatal("回滚")
	}
	foreign := separate(t, c)
	_, bid := dmSetup(t, foreign)
	skillGrant(t, bid)
	denied := fmt.Sprintf(`{"version":1,"action":"load_skill","expected_revision":%d,"number":1}`, v.Revision)
	foreign.expect(t, endpoint+"/actions", random(), denied, 404)
	if got := skillRequest(t, foreign, skillsPath, "", nil).Items; len(got) != 1 || got[0].Scope != "platform" {
		t.Fatal("跨租户索引")
	}
	fixture(t, "update app.grants set constraints=constraints||'{\"skill_denied\":[\"review-notes\"]}',revision=revision+1 where constraints->>'bot'='"+bot+"'")
	if len(discover()) != 0 {
		t.Fatal("禁用策略未先裁决")
	}
	c.expect(t, endpoint+"/actions", random(), denied, 404)
	fixture(t, "update app.grants set constraints=constraints-'skill_denied',revision=revision+1 where constraints->>'bot'='"+bot+"'")
	v = v.act(t, c, "disable")
	v = v.act(t, c, "enable")
	if v.Pin == s.Pin {
		t.Fatal("停用重启复活旧授权")
	}
	v.act(t, c, "delete")
	c.expect(t, endpoint+"/actions", random(), denied, 404)
	if got := discover(); len(got) != 1 || got[0].ID != u.ID {
		t.Fatal("删除后索引")
	}
}

func skillGrant(t *testing.T, bot string) {
	t.Helper()
	fixture(t, "update app.grants set actions=actions||array['skills.read','skills.manage'],revision=revision+1 where constraints->>'bot'='"+bot+"'")
}

func skillRequest(t *testing.T, c client, path, key string, v any) skillView {
	t.Helper()
	var out skillView
	body := ""
	if v != nil {
		b, err := json.Marshal(v)
		check(t, err)
		body = string(b)
	}
	read(t, c.call(t, path, key, body, 200), &out)
	return out
}

func (s skillView) act(t *testing.T, c client, action string) skillView {
	t.Helper()
	in := map[string]any{"action": action, "version": 1, "expected_revision": s.Revision, "number": s.Number}
	if action == "read_skill_resource" {
		in["path"] = reviewPath
	}
	return skillRequest(t, c, skillsPath+"/"+s.ID+"/actions", random(), in)
}

func TestT1401(t *testing.T) {
	t.Run("work_only", func(t *testing.T) {
		for _, name := range []string{"discover", "load_skill", "read_skill_resource"} {
			s, ok := runtime.WorkSpec("work", name)
			if !ok || s.Name != name || s.SideEffectClass != "read" || s.Scope != "information.read.skill" || s.Executor != "product" || s.Timeout <= 0 || !s.Cancel || len(s.SchemaDigest) != 64 {
				t.Errorf("缺工作侧只读合同 %s", name)
			}
			for _, p := range []string{"chat", "dm.reply", "child.inspect"} {
				if _, ok := runtime.WorkSpec(p, name); ok {
					t.Fatal("非工作角色获得执行权")
				}
			}
		}
		if _, ok := runtime.WorkSpec("work", "run_skill_script"); ok {
			t.Fatal("脚本越权")
		}
	})
	t.Run("progressive", func(t *testing.T) {
		c := dmClient(t, controlledDM{}, "publish_complete")
		_, bot := dmSetup(t, c)
		c.expect(t, skillsPath, "", "", 403)
		skillGrant(t, bot)
		meta := skillRequest(t, c, skillsPath, "", nil)
		if len(meta.Items) != 1 {
			t.Fatal("内置索引")
		}
		s := meta.Items[0]
		if s.Name != reviewName || s.Scope != "platform" || s.Body != "" || s.Resource != "" || len(s.Hash) != 64 || s.Pin == "" || s.Source == "" || s.License == "" {
			t.Fatal("元数据缺失或泄漏")
		}
		a := s.act(t, c, "load_skill")
		b := s.act(t, c, "read_skill_resource")
		if !strings.Contains(a.Body, reviewPath) || a.Resource != "" || b.Body != "" || !strings.Contains(b.Resource, "Verify units") || s.Hash != a.Hash || a.Hash != b.Hash || s.act(t, c, "load_skill").Body != a.Body {
			t.Fatal("正文、资源与恢复读取")
		}
		t.Logf("pin=%s hash=%s body=%d resource=%d", s.Pin, s.Hash, len(a.Body), len(b.Resource))
		path := skillsPath + "/" + s.ID + "/actions"
		c.expect(t, path, random(), `{"version":1,"action":"disable","number":1,"expected_revision":1}`, 403)
		c.expect(t, path, random(), `{"version":1,"action":"read_skill_resource","path":"../README.md","number":1,"expected_revision":1}`, 422)
		c.expect(t, path, random(), `{"version":1,"action":"read_skill_resource","path":"assets/private.txt","number":1,"expected_revision":1}`, 404)
		fixture(t, "update app.grants set actions=array_remove(actions,'skills.read'),revision=revision+1 where constraints->>'bot'='"+bot+"'")
		c.expect(t, path, random(), `{"version":1,"action":"load_skill","number":1,"expected_revision":1}`, 403)
		stopCheck(t, "select count(*) from run.effects where tenant_id=(select tenant_id from app.bots where id='"+bot+"')", "0")
	})
	t.Run("worker_binding", func(t *testing.T) {
		c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
			if s.Purpose != "work" {
				if len(s.ToolSpecs) != 1 || s.ToolSpecs[0].Name != "TaskAction" || strings.Contains(fmt.Sprint(s.Messages), "Verify units") {
					t.Error("主模型越界")
				}
				return decisionReply(s, `{"task_description":"校对","actions":[{"op":"start"}],"reply":"已受理。"}`)
			}
			if len(s.ToolSpecs) != 0 || !strings.Contains(s.Messages[1].Content, workerGoal) || !strings.Contains(s.Messages[1].Content, "Verify units") || !strings.Contains(s.Messages[1].Content, reviewPath) {
				t.Error("工作侧缺来源或工具越权")
			}
			return runtime.ModelReply{FinishReason: "stop", Text: originalResult}
		}}, "publish_complete")
		path, bot := dmSetup(t, c)
		grantWorker(t, bot, 1)
		skillGrant(t, bot)
		s := skillRequest(t, c, skillsPath, "", nil).Items[0]
		fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['information.read.skill'],constraints=constraints||'{"work_read":{"kind":"skill","target":"%s","resource":"%s"}}',revision=revision+1 where constraints->>'bot'='%s'`, s.Pin, reviewPath, bot))
		src := postText(t, c, path, workerGoal)
		waitValue(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and body='"+originalResult+"'", "1")
		q := " from run.effects where root_id=(select origin from app.dm_inputs where source_id='" + src.ID + "')"
		stopCheck(t, "select count(*)"+q+" and tool_name='skill' and state='succeeded' and dispatch_generation=1 and receipt->>'sha256'='"+s.Hash+"' and receipt->>'url'='"+s.Pin+"' and receipt->>'effect'=id::text", "1")
		stopCheck(t, "select count(*)"+q+" and kind='model'", "2")
		t.Logf("source=%s bot=%s pin=%s root|child|run|generation|revision|effect=%s", src.ID, bot, s.Pin, fixture(t, "select root_id,task_id,originating_run_id,args_ref->>'generation',args_ref->>'version',id"+q+" and tool_name='skill'"))
		usage := " from run.effects f join app.reservations p on p.effect_id=f.id where f.root_id=(select origin from app.dm_inputs where source_id='" + src.ID + "')"
		stopCheck(t, "select count(*)"+usage+" and p.state='settled'", "2")
		t.Log("purpose|request|effect|micro", fixture(t, "select f.args_ref#>>'{spec,Purpose}',f.request_id,f.id,p.consumed_amount"+usage+" order by f.created_at"))
	})
	t.Run("temporary_zip", testSkillZIP)
	t.Run("versions_and_scope", testSkillVersions)
	t.Run("budget_and_bot", testSkillBudget)
	t.Run("inflight_disable", testSkillRevoke)
}

func skillZIP(t *testing.T, files ...string) string {
	var buf bytes.Buffer
	z := zip.NewWriter(&buf)
	for i := 0; i < len(files); i += 2 {
		h := &zip.FileHeader{Name: files[i], Method: zip.Deflate}
		if files[i+1] == "SYMLINK" {
			h.SetMode(fs.ModeSymlink | 0777)
		}
		w, e := z.CreateHeader(h)
		check(t, e)
		_, e = w.Write([]byte(files[i+1]))
		check(t, e)
	}
	check(t, z.Close())
	return base64.StdEncoding.EncodeToString(buf.Bytes())
}
func testSkillZIP(t *testing.T) {
	c := dmClient(t, controlledDM{}, "publish_complete")
	_, bot := dmSetup(t, c)
	skillGrant(t, bot)
	const md = "---\nname: sample\ndescription: Review text\nlicense: MIT\n---\n# Review\n"
	validate := func(pack string, status int) {
		t.Helper()
		c.expect(t, skillsPath+"/validate", random(), `{"version":1,"package":"`+pack+`"}`, status)
	}
	validate(skillZIP(t, "SKILL.md", md, "references/ok.txt", "ok"), 200)
	for _, p := range []string{"../a.txt", "/tmp/a.txt", "assets/../secret.txt", "assets/a\\b.txt", "assets/C:ads.txt", "assets/%2e%2e/x.txt", "scripts/run.sh", "references/CON.txt", "assets/a./b.txt"} {
		validate(skillZIP(t, "SKILL.md", md, p, "x"), 422)
	}
	for _, bad := range []string{"no header", strings.Replace(md, "MIT", "", 1), strings.Replace(md, "sample", "../x", 1), strings.Replace(md, "license:", "allowed-tools: Stop\nlicense:", 1)} {
		validate(skillZIP(t, "SKILL.md", bad), 422)
	}
	validate("AAAA", 422)
	// 中央目录正常，但本地文件头指向另一个条目。
	raw, err := base64.StdEncoding.DecodeString(skillZIP(t, "SKILL.md", md))
	check(t, err)
	validate(base64.StdEncoding.EncodeToString(bytes.Replace(raw, []byte("SKILL.md"), []byte("../a.txt"), 1)), 422)
	for _, bad := range []string{"scripts/a", "references/setup.exe", "assets/drop.ps1"} {
		validate(skillZIP(t, "SKILL.md", md, bad, "text"), 422)
	}
	validate(skillZIP(t, "SKILL.md", md, "assets/a.txt", "SYMLINK"), 422)
	validate(skillZIP(t, "SKILL.md", md, "assets/a.txt", "a", "assets/A.txt", "b"), 422)
	validate(skillZIP(t, "SKILL.md", md, "assets/a.txt", strings.Repeat("a", 8000)), 422)
	files := []string{"SKILL.md", md}
	for i := range 16 {
		files = append(files, fmt.Sprintf("assets/%d.md", i), "ok")
	}
	validate(skillZIP(t, files...), 422)
	stopCheck(t, "select count(*) from app.documents where tenant_id=(select tenant_id from app.bots where id='"+bot+"')", "0")
}
