//go:build linux

package host

import (
	"crypto/sha256"
	"encoding/base64"
	"fmt"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

// 在已有句柄上核对冲突，不在宿主启动 Shell。
func TestGuestOperationConflict(t *testing.T) {
	d := newGuestDaemon(t.TempDir())
	p := &guestProc{id: "a", opKey: "work"}
	p.cond = sync.NewCond(&p.mu)
	d.byOpKey["work"] = p
	w := httptest.NewRecorder()
	d.handleProcessStart(w, httptest.NewRequest("POST", "/process/start", strings.NewReader(`{"operation_key":"work","cmd":"different"}`)))
	if w.Code != 409 {
		t.Fatalf("changed payload reused, code=%d", w.Code)
	}
}
func TestGuestFiles(t *testing.T) {
	dir := t.TempDir()
	d := newGuestDaemon(dir)
	other := t.TempDir()
	checkFile := func(e error) {
		if e != nil {
			t.Fatal(e)
		}
	}
	checkFile(os.Symlink(other, filepath.Join(dir, "link")))
	data := []byte("hello")
	for _, name := range []string{"link/other", "../other", "nested/../other", "/other"} {
		w := httptest.NewRecorder()
		body := fmt.Sprintf(`{"path":%q,"data_b64":"%s","sha256":"%x"}`, name, base64.StdEncoding.EncodeToString(data), sha256.Sum256(data))
		d.handleFileWrite(w, httptest.NewRequest("POST", "/files/write", strings.NewReader(body)))
		if w.Code != 400 {
			t.Errorf("accepted non-canonical path %q: %d", name, w.Code)
		}
	}
	if ent, e := os.ReadDir(other); e != nil || len(ent) > 0 {
		t.Fatal("changed external fixture")
	}
}

// 只有专用模板能打开 Guest 监听，普通开发环境不能装入预设票据。
func TestGuestBoundary(t *testing.T) {
	t.Setenv("HISUDA_BOX_TOKEN", "synthetic-env-value")
	d := newGuestDaemon(t.TempDir())
	if d.token != "" {
		t.Error("environment injected identity")
	}
	if err := os.Mkdir(filepath.Join(d.workspace, "input"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(d.workspace, "input", "sample"), []byte("local"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("input", filepath.Join(d.workspace, "alias")); err != nil {
		t.Fatal(err)
	}
	w := httptest.NewRecorder()
	d.handleFileRead(w, httptest.NewRequest("POST", "/files/read", strings.NewReader(`{"path":"alias/sample"}`)))
	if w.Code != 400 {
		t.Errorf("alias read status %d", w.Code)
	}
}
