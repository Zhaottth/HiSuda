package live

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

const uploads = "/api/files/uploads"
const fileAction = `{"version":1}`

type upload struct {
	ID      string `json:"upload_id"`
	File    string `json:"file_id"`
	Version int
}

func (u upload) path() string { return uploads + "/" + u.ID }
func fileGrant(t *testing.T, bot string) {
	fixture(t, `update app.grants set actions=actions||array['files.write','files.read','files.task','files.share'],constraints=constraints||'{"storage_bytes":16777216}',revision=revision+1 where tenant_id=(select tenant_id from app.bots where id='`+bot+`')`)
}
func fileStart(t *testing.T, volume string) (client, func()) {
	c, stop := launch(t, t.TempDir(), "", "HISUDA_API_PASSWORD="+os.Getenv("HISUDA_API_PASSWORD"), "HISUDA_FILE_VOLUME="+volume)
	return separate(t, c), stop
}
func fileLogin(t *testing.T, c client) string {
	c.register(t, random()[:24]+"@example.invalid", random())
	b := c.create(t, random()).Bot
	fileGrant(t, b.ID)
	return b.ID
}
func fileRequest(data []byte, name, extra string) string {
	return fmt.Sprintf(`{"version":1,"name":%q,"bytes":%d,"sha256":"%x","media_type":"text/plain"%s}`, name, len(data), sha256.Sum256(data), extra)
}
func beginUpload(t *testing.T, c client, data []byte, name, extra string) upload {
	t.Helper()
	var u, again upload
	k := random()
	body := fileRequest(data, name, extra)
	read(t, c.call(t, uploads, k, body, 200), &u)
	read(t, c.call(t, uploads, k, body, 200), &again)
	if u != again || len(u.ID) != 36 || len(u.File) != 36 || u.Version < 1 {
		t.Fatal("invalid upload receipt")
	}
	c.expect(t, uploads, k, fileRequest(data, "different", extra), 409)
	return u
}
func filePartRequest(t *testing.T, c client, u upload, pos int, data []byte, status int) {
	t.Helper()
	r, e := http.NewRequest("PUT", c.url+u.path()+"/content", bytes.NewReader(data))
	check(t, e)
	r.Header.Set("Content-Type", "application/octet-stream")
	r.Header.Set("Upload-Offset", strconv.Itoa(pos))
	r.Header.Set("Chunk-SHA256", fmt.Sprintf("%x", sha256.Sum256(data)))
	r.Header.Set("Origin", c.url)
	res, e := c.Do(r)
	check(t, e)
	defer res.Body.Close()
	if res.StatusCode != status {
		t.Fatal("part", res.StatusCode, status)
	}
}
func finishUpload(t *testing.T, c client, u upload, promote bool) {
	t.Helper()
	k := random()
	var result map[string]any
	read(t, c.call(t, u.path()+"/complete", k, fileAction, 200), &result)
	if result["version_id"] != u.ID || result["file_id"] != u.File || result["promoted"] != promote || result["state"] != "committed" {
		t.Fatal("invalid commit")
	}
	a, _ := json.Marshal(result)
	var r2 map[string]any
	read(t, c.call(t, u.path()+"/complete", k, fileAction, 200), &r2)
	b, _ := json.Marshal(r2)
	if !bytes.Equal(a, b) {
		t.Fatal("changed commit")
	}
}
func removeFileVersion(t *testing.T, c client, path, key string, status int) {
	t.Helper()
	req, e := http.NewRequest("DELETE", c.url+path, strings.NewReader(fileAction))
	check(t, e)
	req.Header.Set("Origin", c.url)
	req.Header.Set("Idempotency-Key", key)
	req.Header.Set("Content-Type", "application/json")
	res, e := c.Do(req)
	check(t, e)
	defer res.Body.Close()
	if res.StatusCode != status {
		t.Fatal("delete", res.StatusCode, status)
	}
}
func TestT1501(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires isolated volume and PG")
	}
	volume := t.TempDir()
	check(t, os.Chmod(volume, 0700))
	c, stop := fileStart(t, volume)
	email, pass := random()[:24]+"@example.invalid", random()
	c.register(t, email, pass)
	bot := c.create(t, random()).Bot.ID
	data := bytes.Repeat([]byte("large text 中文\n"), 550000)
	c.expect(t, uploads, random(), fileRequest(data, "a", ""), 403)
	fileGrant(t, bot)
	c.expect(t, uploads, random(), fileRequest(data, "../a", ""), 422)
	u := beginUpload(t, c, data, "report.txt", "")
	c.expect(t, uploads, random(), fileRequest(data, "over quota", ""), 409)
	const block = 1 << 20
	filePartRequest(t, c, u, block, data[block:block*2], 409)
	filePartRequest(t, c, u, 0, data[:block], 200)
	filePartRequest(t, c, u, 0, data[:block], 200)
	filePartRequest(t, c, u, 0, make([]byte, block), 409)
	c.expect(t, u.path()+"/complete", random(), fileAction, 409)
	stop()
	c, _ = fileStart(t, volume)
	c.expect(t, password, random(), c.form(t, email, pass, "login"), 200)
	var saved struct{ Received int }
	read(t, c.call(t, u.path(), "", "", 200), &saved)
	if saved.Received != block {
		t.Fatal("missing checkpoint")
	}
	for pos := block; pos < len(data); pos += block {
		filePartRequest(t, c, u, pos, data[pos:min(pos+block, len(data))], 200)
	}
	check(t, os.Chmod(volume, 0500))
	c.expect(t, u.path()+"/complete", random(), fileAction, 503)
	check(t, os.Chmod(volume, 0700))
	if fixture(t, "select count(*) from app.file_versions where state='committed'") != "0" {
		t.Fatal("partial visible")
	}
	// A similarly named object is outside the upload's staging directory.
	witness := filepath.Join(volume, u.ID+".unrelated")
	check(t, os.WriteFile(witness, []byte("untouched"), 0600))
	finishUpload(t, c, u, true)
	if _, e := os.Stat(filepath.Join(volume, u.ID+".parts")); !os.IsNotExist(e) {
		t.Fatal("completed staging left behind")
	}
	if v, e := os.ReadFile(witness); e != nil || string(v) != "untouched" {
		t.Fatal("unrelated file changed")
	}
	f, e := os.Open(filepath.Join(volume, u.ID))
	check(t, e)
	h := sha256.New()
	n, e := io.Copy(h, f)
	check(t, e)
	check(t, f.Close())
	if n != int64(len(data)) || fmt.Sprintf("%x", h.Sum(nil)) != fmt.Sprintf("%x", sha256.Sum256(data)) {
		t.Fatal("storage mismatch")
	}
	t.Logf("volume bytes=%d sha256=%x", n, h.Sum(nil))
	other := separate(t, c)
	fileLogin(t, other)
	other.expect(t, u.path(), "", "", 404)
	extra := fmt.Sprintf(`,"file_id":"%s","base_version":1`, u.File)
	other.expect(t, uploads, random(), fileRequest([]byte("x"), "alias", extra), 404)
	var copies []upload
	for i, name := range []string{"name-one", "name-two", "merged"} {
		content := []byte(fmt.Sprint(i))
		v := beginUpload(t, c, content, name, extra)
		filePartRequest(t, c, v, 0, content, 200)
		copies = append(copies, v)
	}
	// Different authenticated writers race to promote from the same base.
	second := separate(t, c)
	second.expect(t, password, random(), second.form(t, email, pass, "login"), 200)
	results := make(chan int, 2)
	for i, writer := range []client{c, second} {
		go func() { results <- decision(t, writer, copies[i].path()+"/complete", random(), fileAction) }()
	}
	if <-results != 200 || <-results != 200 {
		t.Fatal("race failed")
	}
	finishUpload(t, c, copies[2], false)
	for i, v := range copies {
		raw, e := os.ReadFile(filepath.Join(volume, v.ID))
		check(t, e)
		if string(raw) != strconv.Itoa(i) {
			t.Fatal("conflict object overwritten")
		}
	}
	if fixture(t, "select current_version in (2,3),count(v.id) from app.files f join app.file_versions v on f.id=v.file_id where f.id='"+u.File+"' and v.state='committed' group by current_version") != "t|4" {
		t.Fatal("lost conflict copies")
	}
	c.expect(t, uploads, random(), fileRequest([]byte("z"), "obsolete", extra), 409)
	for _, sample := range []string{"hash", "<script>alert(1)</script>"} {
		content := []byte(sample)
		bad := beginUpload(t, c, content, "unsafe", "")
		if sample == "hash" {
			content = []byte("salt")
		}
		filePartRequest(t, c, bad, 0, content, 200)
		c.expect(t, bad.path()+"/complete", random(), fileAction, 422)
		key := random()
		removeFileVersion(t, c, bad.path(), key, 200)
		removeFileVersion(t, c, bad.path(), key, 200)
		c.expect(t, bad.path()+"/complete", random(), fileAction, 409)
		if _, e := os.Stat(filepath.Join(volume, bad.ID+".parts")); !os.IsNotExist(e) {
			t.Fatal("cancelled staging left behind")
		}
	}
	if fixture(t, "select count(*) from run.runs") != "0" {
		t.Fatal("upload triggered agent")
	}
}

func TestTaskVolume(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires isolated volume and PG")
	}
	volume := t.TempDir()
	check(t, os.Chmod(volume, 0700))
	t.Setenv("HISUDA_FILE_VOLUME", volume)
	c, path, bot := setupWork(t, &computation{}, controlledDM{reply: workReply})
	fileGrant(t, bot)
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['task.approve'],constraints=constraints||'{"approval_seconds":60}',revision=revision+1 where constraints->>'bot'='%s'`, bot))
	postText(t, c, path, workQuestion)
	waitValue(t, "select state from run.tasks", "waiting")
	task := fixture(t, "select id from run.tasks")
	content := []byte("task-only bytes")
	extra := fmt.Sprintf(`,"task_id":"%s"`, task)
	u := beginUpload(t, c, content, "working", extra)
	filePartRequest(t, c, u, 0, content, 200)
	finishUpload(t, c, u, true)
	if fixture(t, "select count(*) from app.files where task_id='"+task+"' and classification='intermediate' and retention_until is not null") != "1" {
		t.Fatal("task scope")
	}
	fixture(t, "update app.grants set revision=revision+1 where constraints->>'bot'='"+bot+"'")
	c.expect(t, u.path(), "", "", 404)
}
