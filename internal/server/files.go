package server

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/Zhaottth/HiSuda/internal/host"
	"image"
	_ "image/jpeg"
	"image/png"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

const partBytes = 1 << 20

var hashPattern = regexp.MustCompile("^[0-9a-f]{64}$")
var errInvalidFile = errors.New("invalid_file_content")

type filePart struct {
	Offset int64  `json:"offset"`
	Bytes  int64  `json:"bytes"`
	SHA    string `json:"sha256"`
}
type fileProof struct {
	Bytes int64  `json:"bytes"`
	SHA   string `json:"sha256"`
	Media string `json:"media_type"`
}
type uploadState struct {
	fileProof
	State    string
	Received int64
	Parts    map[string]filePart
}

func openVolume(path string) (*os.Root, error) {
	info, err := os.Lstat(path)
	if err != nil || !filepath.IsAbs(path) || !info.IsDir() || info.Mode().Perm()&0077 != 0 {
		return nil, errors.New("private_file_volume_required")
	}
	dir, e := os.OpenRoot(path)
	if e != nil {
		return nil, errors.New("file_volume_unavailable")
	}
	return dir, nil
}

func (c *customers) upload(ctx context.Context, token []byte, op, key string, id any, data any) (json.RawMessage, error) {
	var result json.RawMessage
	err := c.db.QueryRow(ctx, "select app.file_upload($1,$2,$3,$4,$5)", token, op, key, id, data).Scan(&result)
	return result, err
}

func (c *customers) files(w http.ResponseWriter, r *http.Request, token []byte, path []string) {
	if c.volume == nil {
		reject(w, 503, "volume_unconfigured")
		return
	}
	select {
	case c.transfers <- struct{}{}:
		defer func() { <-c.transfers }()
	default:
		reject(w, 429, "file_capacity")
		return
	}
	if path[0] != "uploads" {
		c.fileAccess(w, r, token, path)
		return
	}
	ctx := r.Context()
	key := r.Header.Get("Idempotency-Key")
	send := func(data json.RawMessage, e error) {
		if e != nil {
			failure(w, e)
			return
		}
		reply(w, 200, data)
	}
	if len(path) == 1 && r.Method == "POST" {
		var in struct {
			Version int    `json:"version"`
			Name    string `json:"name"`
			File    string `json:"file_id,omitempty"`
			Base    int64  `json:"base_version,omitempty"`
			Task    string `json:"task_id,omitempty"`
			fileProof
		}
		if !decode(w, r, &in, "version", "name", "media_type", "bytes", "sha256", "file_id?", "base_version?", "task_id?") {
			return
		}
		if in.Version != 1 || strings.TrimSpace(in.Name) == "" || strings.ContainsRune(in.Name, 0) || !hashPattern.MatchString(in.SHA) || in.Bytes < 1 || in.Bytes > 64<<20 ||
			in.Task != "" && !uuid.MatchString(in.Task) || in.File != "" && (!uuid.MatchString(in.File) || in.Base < 1) || in.File == "" && in.Base != 0 {
			reject(w, 422, "invalid_upload")
			return
		}
		if in.Media == "video/mp4" || officeMedia(in.Name) != "" || strings.HasPrefix(in.Media, officePrefix) {
			reject(w, 422, "box_output_required")
			return
		}
		send(c.upload(ctx, token, "begin", key, nil, in))
		return
	}
	if len(path) < 2 || !uuid.MatchString(path[1]) {
		reject(w, 404, "not_found")
		return
	}
	id := path[1]
	if len(path) == 2 && r.Method == "DELETE" {
		var in struct{ Version int }
		if !decode(w, r, &in, "version") {
			return
		}
		if in.Version != 1 {
			reject(w, 422, "invalid_version")
			return
		}
		data, err := c.upload(ctx, token, "cancel", key, id, struct{}{})
		if err == nil {
			c.cleanupParts(id, true)
		}
		send(data, err)
		return
	}
	raw, e := c.upload(ctx, token, "inspect", "", id, struct{}{})
	if e != nil {
		failure(w, e)
		return
	}
	var state uploadState
	if json.Unmarshal(raw, &state) != nil || state.Bytes < 1 || !hashPattern.MatchString(state.SHA) {
		reject(w, 503, "invalid_file_record")
		return
	}
	switch {
	case len(path) == 2 && r.Method == "GET":
		reply(w, 200, map[string]any{"upload_id": id, "state": state.State, "received": state.Received, "bytes": state.Bytes})
	case len(path) == 3 && path[2] == "content" && r.Method == "PUT":
		offset, err := strconv.ParseInt(r.Header.Get("Upload-Offset"), 10, 64)
		sum := r.Header.Get("Chunk-SHA256")
		if err != nil || offset < 0 || offset >= state.Bytes || len(r.Header.Values("Upload-Offset")) != 1 || len(r.Header.Values("Chunk-SHA256")) != 1 ||
			!hashPattern.MatchString(sum) || r.Header.Get("Content-Type") != "application/octet-stream" || r.ContentLength != min(partBytes, state.Bytes-offset) {
			reject(w, 422, "invalid_part")
			return
		}
		chunk := filePart{offset, r.ContentLength, sum}
		if state.State != "staging" || offset != state.Received && state.Parts[strconv.FormatInt(offset, 10)] != chunk {
			reject(w, 409, "part_conflict")
			return
		}
		data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, partBytes))
		if err != nil || int64(len(data)) != chunk.Bytes || fmt.Sprintf("%x", sha256.Sum256(data)) != sum {
			reject(w, 422, "part_digest")
			return
		}
		if err = c.persist(ctx, partName(id, chunk), func(out *os.File) error { _, e := out.Write(data); return e }); err != nil {
			reject(w, 503, "part_write_failed")
			return
		}
		send(c.upload(ctx, token, "chunk", "", id, chunk))
	case len(path) == 3 && path[2] == "complete" && r.Method == "POST":
		var in struct{ Version int }
		if !decode(w, r, &in, "version") {
			return
		}
		if in.Version != 1 {
			reject(w, 422, "invalid_version")
			return
		}
		if state.State == "staging" {
			if state.Received != state.Bytes {
				reject(w, 409, "upload_incomplete")
				return
			}
			if err := c.assemble(ctx, id, state); err != nil {
				if errors.Is(err, errInvalidFile) {
					reject(w, 422, "file_integrity_or_type")
				} else {
					reject(w, 503, "volume_commit_unconfirmed")
				}
				return
			}
		}
		result, e := c.upload(ctx, token, "complete", key, id, state.fileProof)
		if e == nil {
			c.cleanupParts(id, false)
		}
		send(result, e)
	default:
		reject(w, 404, "not_found")
	}
}

func partName(id string, p filePart) string {
	return filepath.Join(id+".parts", strconv.FormatInt(p.Offset, 10)+"."+p.SHA)
}

// Only a Server-generated name may cross the volume boundary. PostgreSQL
// never advertises an object before both the bytes and directory are durable.
func (c *customers) persist(ctx context.Context, name string, write func(*os.File) error) (err error) {
	dir := filepath.Dir(name)
	if dir != "." {
		if e := c.volume.Mkdir(dir, 0700); e != nil && !errors.Is(e, os.ErrExist) {
			return e
		}
		info, e := c.volume.Lstat(dir)
		if e != nil || !info.IsDir() || info.Mode().Perm()&0077 != 0 {
			return errors.New("invalid_staging_directory")
		}
	}
	tmp := filepath.Join(dir, "."+nonce())
	f, err := c.volume.OpenFile(tmp, os.O_CREATE|os.O_EXCL|os.O_RDWR, 0600)
	if err != nil {
		return err
	}
	defer func() {
		if tmp != "" {
			err = errors.Join(err, c.volume.Remove(tmp))
		}
	}()
	err = write(f)
	if err == nil {
		err = f.Sync()
	}
	if err = errors.Join(err, f.Close(), ctx.Err()); err != nil {
		return err
	}
	if err = c.volume.Rename(tmp, name); err != nil {
		return err
	}
	tmp = ""
	if dir != "." {
		if err = c.syncDirectory(dir); err != nil {
			return err
		}
	}
	return c.syncDirectory(".")
}

func (c *customers) syncDirectory(dir string) error {
	d, err := c.volume.Open(dir)
	if err != nil {
		return err
	}
	return errors.Join(d.Sync(), d.Close())
}

func (c *customers) regular(name string) (*os.File, error) {
	before, e := c.volume.Lstat(name)
	if e != nil || !before.Mode().IsRegular() {
		return nil, errors.New("invalid_volume_object")
	}
	f, e := c.volume.Open(name)
	if e != nil {
		return nil, e
	}
	info, e := f.Stat()
	if e != nil || !os.SameFile(before, info) {
		return nil, errors.Join(errors.New("object_changed"), f.Close())
	}
	return f, nil
}

func (c *customers) assemble(ctx context.Context, id string, s uploadState) error {
	return c.persist(ctx, id, func(out *os.File) error {
		total := sha256.New()
		for pos := int64(0); pos < s.Bytes; {
			if err := ctx.Err(); err != nil {
				return err
			}
			p := s.Parts[strconv.FormatInt(pos, 10)]
			if p.Offset != pos || p.Bytes != min(partBytes, s.Bytes-pos) || !hashPattern.MatchString(p.SHA) {
				return errInvalidFile
			}
			in, e := c.regular(partName(id, p))
			if e != nil {
				return e
			}
			piece := sha256.New()
			n, e := io.Copy(io.MultiWriter(out, total, piece), io.LimitReader(in, p.Bytes+1))
			if err := errors.Join(e, in.Close()); err != nil {
				return err
			}
			if n != p.Bytes || hex.EncodeToString(piece.Sum(nil)) != p.SHA {
				return errInvalidFile
			}
			pos += n
		}
		if hex.EncodeToString(total.Sum(nil)) != s.SHA {
			return errInvalidFile
		}
		if _, e := out.Seek(0, io.SeekStart); e != nil {
			return e
		}
		return scanFile(ctx, out, s.Media)
	})
}

func scanFile(ctx context.Context, in io.Reader, media string) error {
	buf := bufio.NewReader(in)
	header, e := buf.Peek(512)
	if e != nil && !errors.Is(e, io.EOF) {
		return e
	}
	kind, _, _ := strings.Cut(http.DetectContentType(header), ";")
	if media == "video/mp4" && kind == "video/mp4" && bytes.Contains(header, []byte("moov")) {
		return nil
	}
	if media == skillMedia && kind == "application/zip" {
		data, e := io.ReadAll(io.LimitReader(buf, (64<<10)+1))
		if e == nil {
			if _, ok := parsePackage(ctx, data, make(map[string]string)); ok {
				return nil
			}
		}
		return errInvalidFile
	}
	if kind == "application/zip" && strings.HasPrefix(media, officePrefix) {
		return scanOffice(ctx, buf, media)
	}
	if kind != media {
		return errInvalidFile
	}
	switch media {
	case "text/plain":
		for ctx.Err() == nil {
			ch, n, e := buf.ReadRune()
			if e == io.EOF {
				return nil
			}
			if e != nil {
				return e
			}
			if ch == utf8.RuneError && n == 1 || ch == 0 {
				return errInvalidFile
			}
		}
		return ctx.Err()
	case "image/png", "image/jpeg":
		data, e := io.ReadAll(io.LimitReader(buf, (12<<20)+1))
		if e != nil {
			return e
		}
		if len(data) > 12<<20 {
			return errInvalidFile
		}
		cfg, _, e := image.DecodeConfig(bytes.NewReader(data))
		if e != nil || cfg.Width < 1 || cfg.Height < 1 || cfg.Width > 8192 || cfg.Height > 8192 || cfg.Width*cfg.Height > 12000000 {
			return errInvalidFile
		}
		if _, _, e = image.Decode(bytes.NewReader(data)); e != nil {
			return errInvalidFile
		}
		return ctx.Err()
	}
	return errInvalidFile
}

func (c *customers) cleanupParts(id string, cancelled bool) {
	// Both paths are rooted in the private volume and keyed by the
	// immutable version, never a caller-supplied file name or prefix.
	if !uuid.MatchString(id) {
		log.Print("invalid_cleanup_version")
		return
	}
	err := c.volume.RemoveAll(id + ".parts")
	if cancelled {
		if e := c.volume.Remove(id); e != nil && !errors.Is(e, os.ErrNotExist) {
			err = errors.Join(err, e)
		}
	}
	if errors.Join(err, c.syncDirectory(".")) != nil {
		log.Print("volume_cleanup_pending")
	}
}

func (c *customers) fileAccess(w http.ResponseWriter, r *http.Request, token []byte, path []string) {
	ctx := r.Context()
	if len(path) == 1 && path[0] == "library" && r.Method == "GET" {
		var result json.RawMessage
		if err := c.db.QueryRow(ctx, "select app.file_list($1)", token).Scan(&result); err != nil {
			failure(w, err)
			return
		}
		reply(w, 200, result)
		return
	}
	var file, version, shared, room any
	var suffix string
	switch {
	case (len(path) == 3 || len(path) == 4) && uuid.MatchString(path[0]) && path[1] == "versions":
		v, e := strconv.ParseInt(path[2], 10, 64)
		if e != nil || v < 1 {
			reject(w, 422, "invalid_version")
			return
		}
		file, version = path[0], v
		if len(path) == 4 {
			suffix = path[3]
		}
	case (len(path) == 2 || len(path) == 3) && path[0] == "shared" && uuid.MatchString(path[1]):
		shared = path[1]
		if len(path) == 3 {
			suffix = path[2]
		}
	default:
		reject(w, 404, "not_found")
		return
	}
	var purpose, op, secret string
	var proof []byte
	switch {
	case r.Method == "POST" && suffix == "tickets":
		var in struct {
			Version int
			Purpose string
		}
		if !decode(w, r, &in, "version", "purpose") {
			return
		}
		if in.Version != 1 || (in.Purpose != "preview" && in.Purpose != "download") {
			reject(w, 422, "invalid_purpose")
			return
		}
		op, purpose, secret = "ticket", in.Purpose, nonce()+nonce()
		proof = digest(secret)
	case r.Method == "GET" && suffix == "":
		op, purpose = "read", r.Header.Get("File-Purpose")
		if len(r.Header.Values("File-Ticket")) != 1 || len(r.Header.Values("File-Purpose")) != 1 || !hashPattern.MatchString(r.Header.Get("File-Ticket")) {
			reject(w, 403, "file_ticket_required")
			return
		}
		proof = digest(r.Header.Get("File-Ticket"))
	case shared == nil && (r.Method == "DELETE" && suffix == "" || r.Method == "POST" && (suffix == "share" || suffix == "revoke")):
		var in struct {
			Version int
			Room    string `json:"room_id"`
		}
		if !decode(w, r, &in, "version", "room_id?") {
			return
		}
		if in.Version != 1 || suffix == "share" && !uuid.MatchString(in.Room) || suffix != "share" && in.Room != "" {
			reject(w, 422, "invalid_action")
			return
		}
		op = suffix
		if op == "share" {
			room = in.Room
		}
		if op == "" {
			op = "delete"
		}
	default:
		reject(w, 404, "not_found")
		return
	}
	var result json.RawMessage
	if err := c.db.QueryRow(ctx, "select app.file_access($1,$2,$3,$4,$5,$6,$7,$8,$9)", token, op, r.Header.Get("Idempotency-Key"), file, version, room, shared, proof, purpose).Scan(&result); err != nil {
		failure(w, err)
		return
	}
	var v struct {
		fileProof
		ID   string `json:"version_id"`
		Name string
	}
	if json.Unmarshal(result, &v) != nil || !uuid.MatchString(v.ID) {
		reject(w, 503, "file_record_invalid")
		return
	}
	switch op {
	case "read":
		c.serveVersion(w, r, v.ID, v.fileProof, purpose)
	case "ticket":
		reply(w, 200, map[string]any{"ticket": secret, "name": v.Name, "bytes": v.Bytes, "sha256": v.SHA, "media_type": v.Media})
	default:
		if op == "delete" {
			c.cleanupParts(v.ID, true)
		}
		reply(w, 200, result)
	}
}

func (c *customers) serveVersion(w http.ResponseWriter, r *http.Request, id string, proof fileProof, purpose string) {
	f, e := c.regular(id)
	if e != nil {
		reject(w, 503, "version_unavailable")
		return
	}
	defer func() {
		if f.Close() != nil {
			log.Print("volume_close_failed")
		}
	}()
	h := sha256.New()
	n, e := io.Copy(h, io.LimitReader(f, proof.Bytes+1))
	if e != nil || n != proof.Bytes || hex.EncodeToString(h.Sum(nil)) != proof.SHA {
		reject(w, 503, "version_integrity_failure")
		return
	}
	if _, e = f.Seek(0, io.SeekStart); e != nil {
		reject(w, 503, "volume_read_failed")
		return
	}
	w.Header().Set("Content-Security-Policy", "sandbox; default-src 'none'; frame-ancestors 'none'")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Cross-Origin-Resource-Policy", "same-origin")
	if purpose == "download" {
		w.Header().Set("Content-Disposition", "attachment")
		w.Header().Set("Content-Type", "application/octet-stream")
		http.ServeContent(w, r, "", time.Time{}, f)
		return
	}
	if proof.Media == "text/plain" {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		if _, e = io.Copy(w, io.LimitReader(f, 65536)); e != nil {
			log.Print("preview_interrupted")
		}
		return
	}
	if strings.HasPrefix(proof.Media, officePrefix) {
		reject(w, 422, "preview_unavailable")
		return
	}
	img, _, e := image.Decode(f)
	if e != nil {
		reject(w, 422, "preview_unavailable")
		return
	}
	w.Header().Set("Content-Type", "image/png")
	if e = png.Encode(w, img); e != nil {
		log.Print("preview_interrupted")
	}
}

// Box 只按已授权版本与哈希交换字节，宿主路径不下发。
func (c *customers) boxTransfer(ctx context.Context, job boxDispatch, worker any, op string, vid any, p, out any) error {
	if c.volume == nil {
		return errors.New("volume_unavailable")
	}
	return c.db.QueryRow(ctx, "select app.box_transfer($1,$2,$3,$4,$5,$6)", job.Effect, worker, job.Dispatch, op, vid, p).Scan(out)
}

func (c *customers) boxSource(ctx context.Context, job boxDispatch, worker any) ([]byte, error) {
	a := job.Request
	var s uploadState
	if err := c.boxTransfer(ctx, job, worker, "inspect", a.Version, struct{}{}, &s); err != nil {
		return nil, err
	}
	if s.State != "committed" || s.Bytes <= 0 || s.Bytes > host.MaxBoxFile || s.SHA != a.SHA {
		return nil, errInvalidFile
	}
	in, err := c.regular(a.Version)
	if err != nil {
		return nil, err
	}
	data, err := io.ReadAll(io.LimitReader(in, s.Bytes+1))
	if err = errors.Join(err, in.Close(), ctx.Err()); err != nil {
		return nil, err
	}
	if int64(len(data)) != s.Bytes || fmt.Sprintf("%x", sha256.Sum256(data)) != a.SHA {
		return nil, errInvalidFile
	}
	return data, nil
}

var errUnsafeOutput = errors.New("unsafe_box_output")

// 输出按原 Effect 的固定键使用同一上传、扫描和提交合同。重查只补原版本。
func (c *customers) boxOutput(ctx context.Context, job boxDispatch, worker any, res *host.BoxResponse) error {
	data := res.Data
	if len(data) < 1 || len(data) > host.MaxBoxFile || fmt.Sprintf("%x", sha256.Sum256(data)) != res.Result.SHA {
		return errInvalidFile
	}
	media, _, _ := strings.Cut(http.DetectContentType(data), ";")
	if declared := officeMedia(job.Request.Path); declared != "" {
		media = declared
	}
	if err := scanFile(ctx, bytes.NewReader(data), media); err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return errUnsafeOutput
	}
	proof := fileProof{Bytes: int64(len(data)), SHA: res.Result.SHA, Media: media}
	begin := map[string]any{"name": filepath.Base(job.Request.Path), "bytes": proof.Bytes, "sha256": proof.SHA, "media_type": proof.Media}
	if job.Request.Task != "" {
		begin["task_id"] = job.Request.Task
	}
	var ref struct {
		ID string `json:"upload_id"`
	}
	if err := c.boxTransfer(ctx, job, worker, "begin", nil, begin, &ref); err != nil {
		return err
	}
	if !uuid.MatchString(ref.ID) {
		return errInvalidFile
	}
	var current uploadState
	if err := c.boxTransfer(ctx, job, worker, "inspect", ref.ID, struct{}{}, &current); err != nil {
		return err
	}
	if current.fileProof != proof {
		return errInvalidFile
	}
	if current.State == "staging" {
		chunk := filePart{Offset: 0, Bytes: proof.Bytes, SHA: proof.SHA}
		if err := c.persist(ctx, partName(ref.ID, chunk), func(out *os.File) error { _, err := out.Write(data); return err }); err != nil {
			return err
		}
		var ack struct{ Received int64 }
		if err := c.boxTransfer(ctx, job, worker, "chunk", ref.ID, chunk, &ack); err != nil {
			return err
		}
		if ack.Received != proof.Bytes {
			return errInvalidFile
		}
		current.Parts = map[string]filePart{"0": chunk}
		if err := c.assemble(ctx, ref.ID, current); err != nil {
			return err
		}
	}
	var result struct {
		Version                       string `json:"version_id"`
		Classification, State, SHA256 string
	}
	if err := c.boxTransfer(ctx, job, worker, "complete", ref.ID, proof, &result); err != nil {
		return err
	}
	if result.Version != ref.ID || result.SHA256 != proof.SHA || result.State != "committed" {
		return errInvalidFile
	}
	c.cleanupParts(ref.ID, false)
	res.Result.Version = ref.ID
	res.Result.Class = result.Classification
	return nil
}

func (c *customers) checkBoxBlock(ctx context.Context, a host.BoxAction) bool {
	if c.volume == nil {
		return false
	}
	f, e := c.regular(a.Version)
	if e != nil {
		return false
	}
	defer f.Close()
	h := sha256.New()
	n, e := io.Copy(h, io.LimitReader(f, host.MaxBoxFile+1))
	return ctx.Err() == nil && e == nil && n > 0 && n <= host.MaxBoxFile && hex.EncodeToString(h.Sum(nil)) == a.SHA
}
