package live

import (
	"archive/zip"
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/Zhaottth/HiSuda/internal/host"
	"github.com/Zhaottth/HiSuda/internal/runtime"
)

func TestT2202(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires isolated PG and node")
	}
	l := realBox(t, false)
	fileGrant(t, l.bot)
	l.perform(t, openAction())
	defer l.destroy(t)
	// 反例先行。伪造后缀和截断 ZIP 都不能生成正式文件。
	for i, cmd := range []string{"printf '# heading'", "printf 'PK\\003\\004bad'"} {
		path := fmt.Sprintf("bad%d.pptx", i)
		l.shell(t, cmd+" > "+path, 0)
		r := l.await(t, l.submit(t, random(), host.BoxAction{Action: "save", Path: path}))
		if r.State != "failed" || r.Result.Reason != "output_rejected" {
			t.Fatalf("伪 PPT 已被接受 %s", r.State)
		}
	}
	raw, err := os.ReadFile("testdata/office/report.json")
	check(t, err)
	var fields map[string]string
	check(t, json.Unmarshal(raw, &fields))
	if _, e := runtime.OfficeInput("chat", fields); e == nil {
		t.Fatal("chat office")
	}
	data, e := runtime.OfficeInput("work", fields)
	check(t, e)
	if _, e := runtime.OfficeCommand("work", bytes.Replace(data, []byte("templates"), []byte("untrusted"), 1)); e == nil {
		t.Fatal("template substitution")
	}
	u := beginUpload(t, l.c, data, "office.json", "")
	filePartRequest(t, l.c, u, 0, data, 200)
	finishUpload(t, l.c, u, true)
	l.perform(t, host.BoxAction{Action: "mount", Path: "input/office.json", Version: u.ID, SHA: fmt.Sprintf("%x", sha256.Sum256(data))})
	cmd, e := runtime.OfficeCommand("work", data)
	check(t, e)
	key := random()
	exec := host.BoxAction{Action: "shell", Command: cmd}
	eid := l.submit(t, key, exec)
	p := l.await(t, eid).Result.Process
	if p == nil {
		t.Fatal("office process")
	}
	out, end := l.output(t, p.HandleID, "")
	if !end.Exited || end.ExitCode != 0 || l.submit(t, key, exec) != eid {
		t.Fatalf("office exit %d or effect mismatch", end.ExitCode)
	}
	t.Logf("input=%s sha=%x effect=%s", u.ID, sha256.Sum256(data), eid)
	var hashes map[string]string
	check(t, json.Unmarshal([]byte(out), &hashes))
	type file struct{ ext, version, sha string }
	var files []file
	for _, ext := range []string{"pptx", "docx", "xlsx"} {
		save := host.BoxAction{Action: "save", Path: "office/report." + ext}
		k := random()
		id := l.submit(t, k, save)
		r := l.await(t, id)
		if r.State != "succeeded" || r.Result.Class != "formal" || r.Result.SHA != hashes[ext] || l.submit(t, k, save) != id {
			t.Fatalf("%s commit %s %s", ext, r.State, r.Result.Reason)
		}
		files = append(files, file{ext, r.Result.Version, r.Result.SHA})
		t.Logf("%s effect=%s version=%s sha=%s", ext, id, r.Result.Version, r.Result.SHA)
	}
	l.destroy(t)
	var pptPath string
	for _, f := range files {
		path := "/api/files/" + fixture(t, "select file_id from app.file_versions where id='"+f.version+"'") + "/versions/1"
		if f.ext == "pptx" {
			pptPath = path
		}
		ticket := fileTicket(t, l.c, path, "download")
		data := readFile(t, l.c, path, ticket, "download", "", 200)
		if fmt.Sprintf("%x", sha256.Sum256(data)) != f.sha {
			t.Fatal("download")
		}
		check(t, runtime.CheckOffice(t.Context(), f.ext, data))
		z, e := zip.NewReader(bytes.NewReader(data), int64(len(data)))
		check(t, e)
		pages, notes := 0, 0
		for _, part := range z.File {
			if strings.HasPrefix(part.Name, "ppt/slides/slide") || strings.HasPrefix(part.Name, "ppt/notesSlides/notesSlide") {
				body, e := part.Open()
				check(t, e)
				b, e := io.ReadAll(body)
				check(t, e)
				check(t, body.Close())
				if bytes.Contains(b, []byte("{{")) || !bytes.Contains(b, []byte("<a:t")) {
					t.Fatal("not editable")
				}
				if strings.HasPrefix(part.Name, "ppt/slides/") {
					pages++
				} else {
					notes++
				}
			}
		}
		if f.ext == "pptx" && (pages != 8 || notes != 8) {
			t.Fatal("page count")
		}
		if dir := os.Getenv("HISUDA_TEST_OFFICE_OUT"); dir != "" {
			target, e := os.OpenFile(filepath.Join(dir, "report."+f.ext), os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
			check(t, e)
			_, e = target.Write(data)
			check(t, e)
			check(t, target.Close())
		}
	}
	// 原件先入库，重启后由原身份显式分享，一次性票据丢失只补下载。
	l.stop()
	t.Setenv("HISUDA_FILE_VOLUME", l.volume)
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		r := workReply(s)
		var spec struct {
			Properties struct{ Attachment struct{ Enum []string } }
		}
		if len(s.ToolSpecs) != 1 || json.Unmarshal([]byte(s.ToolSpecs[0].InputSchema), &spec) != nil || len(spec.Properties.Attachment.Enum) != 2 {
			t.Error("missing granted attachment")
			return r
		}
		r.Call.Arguments = fmt.Sprintf(`{"body":"这是已核对的演示文稿。","attachment":"%s"}`, spec.Properties.Attachment.Enum[0])
		return r
	}}, "publish_complete")
	c.Jar = l.c.Jar
	grantDM(t, l.bot)
	dm := fixture(t, "select default_dm_id from app.bots where id='"+l.bot+"'")
	var share struct {
		ID string `json:"share_id"`
	}
	read(t, c.call(t, pptPath+"/share", random(), fmt.Sprintf(`{"version":1,"room_id":"%s"}`, dm), 200), &share)
	shared := "/api/files/shared/" + share.ID
	c.expect(t, shared+"/tickets", random(), `{"version":1,"purpose":"download"}`, 403)
	var a, b accepted
	msg := "/api/rooms/" + dm + "/messages"
	k := random()
	const body = `{"version":1,"body":"请发我授权的八页演示文稿。"}`
	read(t, c.call(t, msg, k, body, 202), &a)
	waitDM(t, 1)
	read(t, c.call(t, msg, k, body, 202), &b)
	if a != b || fixture(t, "select count(*) from app.messages where reply_to_id='"+a.ID+"' and file_share='"+share.ID+"'") != "1" {
		t.Fatal("publication replay")
	}
	ticket := fileTicket(t, c, shared, "download")
	readFile(t, c, shared, ticket, "download", "bytes=0-9", 206)
	readFile(t, c, shared, ticket, "download", "", 403)
	if got := readFile(t, c, shared, fileTicket(t, c, shared, "download"), "download", "", 200); fmt.Sprintf("%x", sha256.Sum256(got)) != files[0].sha {
		t.Fatal("recovery")
	}
	t.Logf("input message=%s, share=%s, one publication", a.ID, share.ID)
}
