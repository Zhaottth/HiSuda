package live

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"image"
	"image/png"
	"io"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"testing"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

func fileTicket(t *testing.T, c client, path, purpose string) string {
	t.Helper()
	var data struct{ Ticket string }
	read(t, c.call(t, path+"/tickets", random(), fmt.Sprintf(`{"version":1,"purpose":"%s"}`, purpose), 200), &data)
	if len(data.Ticket) != 64 {
		t.Fatal("missing ticket")
	}
	return data.Ticket
}

func readFile(t *testing.T, c client, path, key, purpose, span string, want int) []byte {
	t.Helper()
	req, e := http.NewRequest("GET", c.url+path, nil)
	check(t, e)
	req.Header.Set("File-Purpose", purpose)
	req.Header.Set("File-Ticket", key)
	if span != "" {
		req.Header.Set("Range", span)
	}
	res, e := c.Do(req)
	check(t, e)
	defer res.Body.Close()
	if res.StatusCode != want {
		t.Fatalf("read %d want %d", res.StatusCode, want)
	}
	if want == 200 && (res.Header.Get("X-Content-Type-Options") != "nosniff" || !strings.Contains(res.Header.Get("Content-Security-Policy"), "sandbox") || res.Header.Get("Cache-Control") != "no-store") {
		t.Fatal("preview policy")
	}
	b, e := io.ReadAll(res.Body)
	check(t, e)
	return b
}

func TestT1502(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh with an isolated database and volume")
	}
	t.Run("skill_resources", testSkillResources)
	t.Run("file_access", func(t *testing.T) {
		if os.Getenv("HISUDA_LIVE") != "" {
			t.Fatal("controlled publication only")
		}
		web := os.Getenv("WEB_SESSION")
		if web != "" {
			if web != "files" && web != "file-preview" {
				t.Fatal("wrong browser session")
			}
			root, e := filepath.Abs("../../web/dist")
			check(t, e)
			t.Setenv("HISUDA_WEB_ROOT", root)
		}
		dir := t.TempDir()
		check(t, os.Chmod(dir, 0700))
		t.Setenv("HISUDA_FILE_VOLUME", dir)
		c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
			if s.Purpose == "composer_prediction" {
				if web == "" || len(s.ToolSpecs) != 0 {
					t.Error("unexpected prediction")
				}
				return runtime.ModelReply{FinishReason: "stop", Text: `{"suggestion":"能再发一次这份文件吗？"}`}
			}
			r := workReply(s)
			var schema struct {
				Properties struct{ Attachment struct{ Enum []string } }
			}
			if json.Unmarshal([]byte(s.ToolSpecs[0].InputSchema), &schema) == nil && len(schema.Properties.Attachment.Enum) == 2 {
				r.Call.Arguments = fmt.Sprintf(`{"body":"这是已授权的文件版本。","attachment":"%s"}`, schema.Properties.Attachment.Enum[0])
			} else {
				r.Call.Arguments = `{"body":"当前没有可交付的文件。"}`
			}
			return r
		}}, "publish_complete")
		email, pass := random()[:20]+"@example.invalid", random()
		c.register(t, email, pass)
		var row botResult
		read(t, c.call(t, bots, random(), `{"version":1,"name":"hisuda"}`, 201), &row)
		bot := row.Bot
		grantDM(t, bot.ID)
		fileGrant(t, bot.ID)
		if web != "" {
			grantPrediction(t, bot.ID)
		}
		content := []byte("杭州 · 周末散步\n\n周六  09:00  曲院风荷\n沿杨公堤向南走，在花港观鱼附近午餐。\n\n周日  10:30  中国茶叶博物馆\n雨天留在室内看展，晴天沿茶园慢走。")
		u := beginUpload(t, c, content, "周末散步计划.txt", "")
		filePartRequest(t, c, u, 0, content, 200)
		finishUpload(t, c, u, true)
		path := "/api/files/" + u.File + "/versions/1"
		c.expect(t, "/api/files/library", "", "", 200)
		if web != "" {
			resp := c.call(t, "/", "", "", 200)
			spki := sha256.Sum256(resp.TLS.PeerCertificates[0].RawSubjectPublicKeyInfo)
			resp.Body.Close()
			data, e := json.Marshal(map[string]string{"email": email, "password": pass, "pin": base64.StdEncoding.EncodeToString(spki[:]), "url": c.url, "mode": web})
			check(t, e)
			testDir := os.Getenv("HISUDA_TEST_DIR")
			check(t, os.WriteFile(filepath.Join(testDir, "browser.json"), data, 0600))
			stop := make(chan os.Signal, 1)
			signal.Notify(stop, syscall.SIGTERM, os.Interrupt)
			defer signal.Stop(stop)
			t.Logf("Browser ready %s pid=%d dir=%s", c.url, os.Getpid(), testDir)
			<-stop
			return
		}
		ticket := fileTicket(t, c, path, "download")
		other := separate(t, c)
		fileLogin(t, other)
		readFile(t, other, path, ticket, "download", "", 404)
		readFile(t, c, path, ticket, "preview", "", 403)
		got := readFile(t, c, path, ticket, "download", "", 200)
		if sha256.Sum256(got) != sha256.Sum256(content) {
			t.Fatal("download hash")
		}
		t.Logf("version=%s bytes=%d sha256=%x", u.ID, len(got), sha256.Sum256(got))
		readFile(t, c, path, ticket, "download", "", 403)
		if !bytes.Equal(readFile(t, c, path, fileTicket(t, c, path, "download"), "download", "bytes=4-8", 206), content[4:9]) {
			t.Fatal("range")
		}
		if !bytes.Equal(readFile(t, c, path, fileTicket(t, c, path, "preview"), "preview", "", 200), content) {
			t.Fatal("preview")
		}
		var picture bytes.Buffer
		check(t, png.Encode(&picture, image.NewRGBA(image.Rect(0, 0, 10, 10))))
		picture.WriteString("<script>private</script>")
		var pic upload
		body := strings.Replace(fileRequest(picture.Bytes(), "image.png", ""), "text/plain", "image/png", 1)
		read(t, c.call(t, uploads, random(), body, 200), &pic)
		filePartRequest(t, c, pic, 0, picture.Bytes(), 200)
		finishUpload(t, c, pic, true)
		pp := "/api/files/" + pic.File + "/versions/1"
		safe := readFile(t, c, pp, fileTicket(t, c, pp, "preview"), "preview", "", 200)
		if bytes.Contains(safe, []byte("<script>")) {
			t.Fatal("active content")
		}
		if _, e := png.Decode(bytes.NewReader(safe)); e != nil {
			t.Fatal("invalid re-encoding")
		}
		shareBody := fmt.Sprintf(`{"version":1,"room_id":"%s"}`, bot.DM)
		var share struct {
			ID string `json:"share_id"`
		}
		read(t, c.call(t, path+"/share", random(), shareBody, 200), &share)
		c.expect(t, pp+"/share", random(), shareBody, 409)
		shared := "/api/files/shared/" + share.ID
		c.expect(t, shared+"/tickets", random(), `{"version":1,"purpose":"download"}`, 403)
		m := postText(t, c, "/api/rooms/"+bot.DM+"/messages", "请把已授权文件发给我。")
		// 同库运行的技能资源测试也会产生已完成的任务。只等本条私聊。
		waitValue(t, "select count(*) from run.runs where state<>'active' and root_id=(select origin from app.dm_inputs where source_id='"+m.ID+"')", "1")
		if fixture(t, "select count(*) from app.messages m join app.publications p on m.id=p.message_id where m.reply_to_id='"+m.ID+"' and m.file_share='"+share.ID+"' and p.receipts->>'file_share'=m.file_share::text") != "1" {
			t.Fatal("publication missing")
		}
		proof := fileTicket(t, c, shared, "download")
		if !bytes.Equal(readFile(t, c, shared, proof, "download", "", 200), content) {
			t.Fatal("shared bytes")
		}
		proof = fileTicket(t, c, shared, "preview")
		c.expect(t, path+"/revoke", random(), fileAction, 200)
		readFile(t, c, shared, proof, "preview", "", 403)
		// A stale grant must neither release the old version nor block
		// the owner's next explicit decision for a different file.
		read(t, c.call(t, path+"/share", random(), shareBody, 200), &share)
		fixture(t, "update app.grants set revision=revision+1 where constraints->>'bot'='"+bot.ID+"'")
		var listed struct {
			Files []struct {
				Room string `json:"room_id"`
			}
		}
		read(t, c.call(t, "/api/files/library", "", "", 200), &listed)
		if len(listed.Files) != 2 || listed.Files[0].Room != "" || listed.Files[1].Room != "" {
			t.Fatal("stale share in library")
		}
		c.expect(t, pp+"/share", random(), shareBody, 200)
		if fixture(t, "select count(*) from app.file_shares where revoked_at is null and version_id='"+pic.ID+"'") != "1" {
			t.Fatal("new version not released")
		}
		old := fileTicket(t, c, path, "download")
		key := random()
		removeFileVersion(t, c, path, key, 200)
		removeFileVersion(t, c, path, key, 200)
		readFile(t, c, path, old, "download", "", 404)
		if _, e := os.Stat(filepath.Join(dir, u.ID)); !os.IsNotExist(e) {
			t.Fatal("retained deleted bytes")
		}
		old = fileTicket(t, c, pp, "download")
		fixture(t, "update app.grants set actions=array_remove(actions,'files.read'),revision=revision+1 where constraints->>'bot'='"+bot.ID+"'")
		readFile(t, c, pp, old, "download", "", 403)
	})
}

const packageMD = "---\nname: sample\ndescription: Review text\nlicense: MIT\n---\n# Review\n"

func uploadPackage(t *testing.T, c client, pack string) (upload, string) {
	t.Helper()
	raw, e := base64.StdEncoding.DecodeString(pack)
	check(t, e)
	var u upload
	body := strings.Replace(fileRequest(raw, "sample.zip", ""), "text/plain", "application/vnd.hisuda.skill+zip", 1)
	read(t, c.call(t, uploads, random(), body, 200), &u)
	filePartRequest(t, c, u, 0, raw, 200)
	finishUpload(t, c, u, true)
	return u, fmt.Sprintf("%x", sha256.Sum256(raw))
}
func packageRequest(id, sum string) string {
	return fmt.Sprintf(`{"version":1,"version_id":%q,"sha256":%q,"scope":"bot"}`, id, sum)
}

func packageGrant(t *testing.T, bot string) {
	fixture(t, `update app.grants set constraints=constraints||'{"bot":"`+bot+`"}',revision=revision+1 where tenant_id=(select tenant_id from app.bots where id='`+bot+`')`)
	skillGrant(t, bot)
}
func testSkillResources(t *testing.T) {
	t.Run("worker", testPackageWorker)
	volume := t.TempDir()
	c, stop := fileStart(t, volume)
	defer stop()
	bot := fileLogin(t, c)
	packageGrant(t, bot)
	// 真实扫描入口，不以 /validate 的结果代替正式上传。
	for _, pair := range [][2]string{{"../escape.txt", "x"}, {"references/a.txt", "SYMLINK"}, {"assets/huge.txt", strings.Repeat("a", 8000)}, {"scripts/run.sh", "echo unsafe"}, {"requirements.txt", "unapproved"}} {
		raw, e := base64.StdEncoding.DecodeString(skillZIP(t, "SKILL.md", packageMD, pair[0], pair[1]))
		check(t, e)
		var unsafe upload
		read(t, c.call(t, uploads, random(), strings.Replace(fileRequest(raw, "unsafe.zip", ""), "text/plain", "application/vnd.hisuda.skill+zip", 1), 200), &unsafe)
		filePartRequest(t, c, unsafe, 0, raw, 200)
		c.expect(t, unsafe.path()+"/complete", random(), fileAction, 422)
	}
	pack := skillZIP(t, "SKILL.md", packageMD, reviewPath, "read only this", "assets/private.txt", "other")
	u, sum := uploadPackage(t, c, pack)
	path := skillsPath + "/import"
	body := packageRequest(u.ID, sum)
	key := random()
	c.expect(t, path, random(), packageRequest(u.ID, strings.Repeat("0", 64)), 404)
	other := separate(t, c)
	packageGrant(t, fileLogin(t, other))
	other.expect(t, path, random(), body, 404)
	var s, again skillView
	read(t, c.call(t, path, key, body, 200), &s)
	read(t, c.call(t, path, key, body, 200), &again)
	if s.ID == "" || s.ID != again.ID || s.State != "disabled" || s.Body != "" {
		t.Fatal("import receipt")
	}
	s = s.act(t, c, "enable")
	if x := s.act(t, c, "load_skill"); x.Body != "# Review\n" || x.Resource != "" {
		t.Fatal("eager read")
	}
	if s.act(t, c, "read_skill_resource").Resource != "read only this" {
		t.Fatal("resource")
	}
	u2, h2 := uploadPackage(t, c, skillZIP(t, "SKILL.md", packageMD, reviewPath, "second"))
	update := strings.TrimSuffix(packageRequest(u2.ID, h2), "}") + fmt.Sprintf(`,"skill_id":%q,"expected_revision":%d}`, s.ID, s.Revision)
	var draft skillView
	read(t, c.call(t, path, random(), update, 200), &draft)
	if draft.ID != s.ID || draft.Number != 2 || draft.Available || draft.Hash == s.Hash {
		t.Fatal("version binding")
	}
	draft = draft.act(t, c, "enable")
	if draft.act(t, c, "read_skill_resource").Resource != "second" {
		t.Fatal("second resource")
	}
	s.Revision = draft.Revision
	s = s.act(t, c, "rollback")
	if s.act(t, c, "read_skill_resource").Resource != "read only this" {
		t.Fatal("rollback")
	}
	route := skillsPath + "/" + s.ID + "/actions"
	export := fmt.Sprintf(`{"version":1,"action":"export","expected_revision":%d,"number":1}`, s.Revision)
	var got struct{ Package string }
	read(t, c.call(t, route, random(), export, 200), &got)
	if got.Package != pack {
		t.Fatal("export bytes")
	}
	other.expect(t, route, random(), export, 404)
	bad := strings.Replace(export, `"export"`, `"read_skill_resource","path":"assets/../private.txt"`, 1)
	c.expect(t, route, random(), bad, 422)
	fixture(t, "update app.grants set actions=array_remove(actions,'files.read'),revision=revision+1 where constraints->>'bot'='"+bot+"'")
	c.expect(t, route, random(), export, 404)
	fileGrant(t, bot)
	obj := filepath.Join(volume, u.ID)
	check(t, os.Rename(obj, obj+".missing"))
	c.expect(t, route, random(), export, 409)
	check(t, os.Rename(obj+".missing", obj))
	removeFileVersion(t, c, "/api/files/"+u.File+"/versions/1", random(), 200)
	c.expect(t, route, random(), export, 404)
	c.expect(t, path, key, body, 404)
	if len(skillRequest(t, c, skillsPath+"/discover", random(), map[string]any{"version": 1, "name": "sample"}).Items) != 0 {
		t.Fatal("deleted package visible")
	}
	t.Logf("version=%s sha256=%s pin=%s", u.ID, sum, s.Pin)
}

func testPackageWorker(t *testing.T) {
	volume := t.TempDir()
	check(t, os.Chmod(volume, 0700))
	t.Setenv("HISUDA_FILE_VOLUME", volume)
	c := dmClient(t, controlledDM{reply: func(spec runtime.ModelSpec) runtime.ModelReply {
		body := fmt.Sprint(spec.Messages)
		if strings.Contains(body, "hidden-entry") {
			t.Error("unexpected entry")
		}
		if spec.Purpose != "work" {
			if strings.Contains(body, "worker-entry") {
				t.Error("chat received resource")
			}
			return decisionReply(spec, `{"task_description":"校对","actions":[{"op":"start"}],"reply":"已受理。"}`)
		}
		if !strings.Contains(body, "worker-entry") {
			t.Error("missing resource")
		}
		return runtime.ModelReply{FinishReason: "stop", Text: originalResult}
	}}, "publish_complete")
	path, bot := dmSetup(t, c)
	grantWorker(t, bot, 1)
	skillGrant(t, bot)
	fileGrant(t, bot)
	u, h := uploadPackage(t, c, skillZIP(t, "SKILL.md", packageMD, reviewPath, "worker-entry", "assets/other.txt", "hidden-entry"))
	var s skillView
	read(t, c.call(t, skillsPath+"/import", random(), packageRequest(u.ID, h), 200), &s)
	s = s.act(t, c, "enable")
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['information.read.skill'],constraints=constraints||'{"work_read":{"kind":"skill","target":"%s","resource":"%s"}}',revision=revision+1 where constraints->>'bot'='%s'`, s.Pin, reviewPath, bot))
	src := postText(t, c, path, workerGoal)
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and body='"+originalResult+"'", "1")
	q := " from run.effects where root_id=(select origin from app.dm_inputs where source_id='" + src.ID + "') and tool_name='skill' and state='succeeded' and receipt->>'sha256'='" + s.Hash + "'"
	stopCheck(t, "select count(*)"+q, "1")
	t.Logf("source=%s pin=%s effect|run|generation|revision=%s", src.ID, s.Pin, fixture(t, "select id,originating_run_id,args_ref->>'generation',args_ref->>'version'"+q))
}
