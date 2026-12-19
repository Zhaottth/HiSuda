package server

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strings"
	"unicode/utf8"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

var (
	skillName   = regexp.MustCompile(`^[a-z0-9]+(-[a-z0-9]+)*$`)
	skillPart   = regexp.MustCompile(`^[a-zA-Z0-9_-][a-zA-Z0-9_.-]{0,63}$`)
	skillDevice = regexp.MustCompile(`(?i)^(con|prn|aux|nul|com[0-9]|lpt[0-9])$`)
)

type skillInput struct {
	Version     int    `json:"version"`
	Name        string `json:"name,omitempty"`
	Description string `json:"description,omitempty"`
	License     string `json:"license,omitempty"`
	Scope       string `json:"scope,omitempty"`
	Body        string `json:"body,omitempty"`
	Action      string `json:"action,omitempty"`
	Number      int    `json:"number,omitempty"`
	Revision    int64  `json:"expected_revision,omitempty"`
	Path        string `json:"path,omitempty"`
}

func validSkillText(s string, n int) bool {
	return len(s) <= n && strings.TrimSpace(s) != "" && utf8.ValidString(s) && !strings.ContainsRune(s, 0)
}

func validSkillName(name string) bool { return len(name) <= 64 && skillName.MatchString(name) }

func (p skillInput) validText() bool {
	switch p.License {
	case "CC0-1.0", "MIT", "Apache-2.0", "private":
	default:
		return false
	}
	return validSkillText(p.Description, 240) && !strings.ContainsAny(p.Description, "\r\n") && validSkillText(p.Body, 3072)
}

// 严格相对路径，不做 URL 解码或清理后重试，所有资源只在包内查找。
func skillPath(s string) bool {
	if len(s) > 192 {
		return false
	}
	parts := strings.Split(s, "/")
	if len(parts) < 2 || len(parts) > 5 || (parts[0] != "references" && parts[0] != "assets") {
		return false
	}
	for _, p := range parts[1:] {
		base, _, _ := strings.Cut(p, ".")
		if !skillPart.MatchString(p) || strings.HasSuffix(p, ".") || skillDevice.MatchString(base) {
			return false
		}
	}
	return strings.HasSuffix(s, ".txt") || strings.HasSuffix(s, ".md")
}

func (c *customers) skills(w http.ResponseWriter, r *http.Request, token []byte, tail []string) {
	ctx := r.Context()
	var p skillInput
	var doc *string
	var op string
	var fields []string
	invalid := func() { reject(w, 422, "invalid_skill") }
	switch {
	case len(tail) == 0 && r.Method == "GET":
		op = "discover"
	case r.Method != "POST":
		reject(w, 404, "unknown_route")
		return
	case len(tail) == 0:
		op = "create"
		fields = []string{"version", "name", "scope", "description", "license", "body"}
	case len(tail) == 1 && tail[0] == "discover":
		op = "discover"
		fields = []string{"version", "name"}
	case len(tail) == 1 && tail[0] == "import":
		c.importSkill(w, r, token)
		return
	case len(tail) == 1 && tail[0] == "validate":
		c.checkSkillPackage(w, r, token)
		return
	case len(tail) == 2 && uuid.MatchString(tail[0]) && tail[1] == "versions":
		op = "version"
		doc = &tail[0]
		fields = []string{"version", "expected_revision", "description", "license", "body"}
	case len(tail) == 2 && uuid.MatchString(tail[0]) && tail[1] == "actions":
		doc = &tail[0]
		fields = []string{"version", "expected_revision", "action", "number", "path?"}
	default:
		reject(w, 404, "unknown_route")
		return
	}
	if fields != nil {
		if !decodeLimit(w, r, &p, 16384, fields...) {
			return
		}
		if p.Version != 1 || doc != nil && p.Revision <= 0 {
			invalid()
			return
		}
	}
	if op == "" {
		op = p.Action
		if p.Number < 1 || p.Number > 128 || op != "read_skill_resource" && p.Path != "" {
			invalid()
			return
		}
	}
	var out json.RawMessage
	var err error
	switch op {
	case "discover", "load_skill", "read_skill_resource", "export":
		if op == "discover" && (doc != nil || fields != nil && !validSkillName(p.Name)) || op == "read_skill_resource" && !skillPath(p.Path) {
			invalid()
			return
		}
		if op != "export" {
			spec, ok := runtime.WorkSpec("work", op)
			if !ok || spec.SideEffectClass != "read" {
				reject(w, 403, "access_denied")
				return
			}
			var cancel context.CancelFunc
			ctx, cancel = context.WithTimeout(ctx, spec.Timeout)
			defer cancel()
		}
		if op == "discover" {
			err = c.db.QueryRow(ctx, "select app.discover_skills($1,$2)", token, p.Name).Scan(&out)
		} else {
			readSkill := func() error {
				return c.db.QueryRow(ctx, "select app.read_skill($1,$2,$3,$4,$5,$6)", token, doc, p.Number, p.Revision, op, p.Path).Scan(&out)
			}
			err = readSkill()
			var ref packageRef
			if err == nil && json.Unmarshal(out, &ref) == nil && ref.ID != "" {
				data, ok := c.packageBytes(ctx, ref)
				if !ok {
					reject(w, 409, "package_unavailable")
					return
				}
				// 读盘后重验 ACL 与文档修订，导出原始包。
				err = readSkill()
				if err == nil && op == "export" {
					var result map[string]any
					if json.Unmarshal(out, &result) != nil {
						reject(w, 409, "invalid_package")
						return
					}
					result["package"] = data
					reply(w, 200, result)
					return
				}
			}
		}
	case "create", "version", "enable", "disable", "rollback", "delete":
		if op == "create" && (doc != nil || !validSkillName(p.Name) || p.Scope != "user" && p.Scope != "bot") ||
			(op == "create" || op == "version") && !p.validText() {
			invalid()
			return
		}
		err = c.db.QueryRow(ctx, "select app.change_skill($1,$2,$3,$4,$5)", token, r.Header.Get("Idempotency-Key"), doc, op, p).Scan(&out)
	default:
		invalid()
		return
	}
	if err != nil {
		failure(w, err)
		return
	}
	reply(w, 200, out)
}

func (c *customers) checkSkillPackage(w http.ResponseWriter, r *http.Request, token []byte) {
	var in struct {
		Version int
		Package []byte
	}
	if !decodeLimit(w, r, &in, 90000, "version", "package") {
		return
	}
	// 先核对当前读取范围。临时校验不持久化、挂载或授予使用权。
	var catalog json.RawMessage
	if err := c.db.QueryRow(r.Context(), "select app.discover_skills($1,'')", token).Scan(&catalog); err != nil {
		failure(w, err)
		return
	}
	meta, ok := validateSkillZip(r.Context(), in.Package)
	if in.Version != 1 || !ok {
		reject(w, 422, "invalid_package")
		return
	}
	reply(w, 200, map[string]any{"name": meta.Name, "description": meta.Description, "license": meta.License, "state": "validation_only"})
}

// 只接收纯文本的受限 ZIP 子集。拒绝额外属性、链接、脚本和混淆路径，绝不落盘。
func validateSkillZip(ctx context.Context, raw []byte) (skillInput, bool) {
	return parsePackage(ctx, raw, nil)
}
func parsePackage(ctx context.Context, raw []byte, entries map[string]string) (skillInput, bool) {
	var meta skillInput
	if len(raw) > 64<<10 || !bytes.HasPrefix(raw, []byte("PK\x03\x04")) {
		return meta, false
	}
	z, err := zip.NewReader(bytes.NewReader(raw), int64(len(raw)))
	if err != nil || len(z.File) > 16 || z.Comment != "" {
		return meta, false
	}
	seen := map[string]bool{}
	left := int64(64 << 10)
	next := int64(0)
	for _, f := range z.File {
		name := strings.ToLower(f.Name)
		if ctx.Err() != nil || seen[name] || f.Flags & ^uint16(0x808) != 0 || len(f.Extra) != 0 || !f.Mode().IsRegular() ||
			f.Method != zip.Store && f.Method != zip.Deflate || f.Name != "SKILL.md" && !skillPath(f.Name) && !(entries != nil && f.Name == "scripts/run.py" && f.UncompressedSize64 <= 3072) ||
			f.CompressedSize64 > uint64(len(raw)) || f.UncompressedSize64 > 16<<10 || f.UncompressedSize64 > uint64(left) ||
			f.UncompressedSize64 > 32*f.CompressedSize64 {
			return meta, false
		}
		seen[name] = true
		// archive/zip 按中央目录取名。另核对连续的本地文件头，拒绝重名映射和隐藏条目。
		offset, e := f.DataOffset()
		if e != nil || offset != next+30+int64(len(f.Name)) || offset > int64(len(raw)) {
			return meta, false
		}
		h := raw[next:offset]
		le := binary.LittleEndian
		if string(h[:4]) != "PK\x03\x04" || le.Uint16(h[6:]) != f.Flags || le.Uint16(h[8:]) != f.Method ||
			int(le.Uint16(h[26:])) != len(f.Name) || le.Uint16(h[28:]) != 0 || string(h[30:]) != f.Name {
			return meta, false
		}
		next = offset + int64(f.CompressedSize64)
		if f.Flags&8 != 0 {
			if next+16 > int64(len(raw)) || string(raw[next:next+4]) != "PK\x07\x08" {
				return meta, false
			}
			next += 16
		}
		file, e := f.Open()
		if e != nil {
			return meta, false
		}
		b, e := io.ReadAll(io.LimitReader(file, int64(f.UncompressedSize64)+1))
		closeErr := file.Close()
		if e != nil || closeErr != nil || uint64(len(b)) != f.UncompressedSize64 || !validSkillText(string(b), 16<<10) {
			return meta, false
		}
		left -= int64(len(b))
		if entries != nil && f.Name != "SKILL.md" {
			entries[f.Name] = string(b)
		}
		if f.Name == "SKILL.md" {
			var ok bool
			meta, ok = parseSkillMarkdown(strings.ReplaceAll(string(b), "\r\n", "\n"))
			if !ok {
				return meta, false
			}
		}
	}
	end := len(raw) - 22
	return meta, seen["skill.md"] && end >= 0 && string(raw[end:end+4]) == "PK\x05\x06" &&
		next == int64(binary.LittleEndian.Uint32(raw[end+16:])) && next+int64(binary.LittleEndian.Uint32(raw[end+12:])) == int64(end)
}

// 仅支持三个单行普通标量。拒绝重复键、别名与未启用的权限声明。
func parseSkillMarkdown(text string) (skillInput, bool) {
	var meta skillInput
	header, rest, ok := strings.Cut(text, "\n---\n")
	if !ok || !strings.HasPrefix(header, "---\n") {
		return meta, false
	}
	fields := map[string]*string{"name": &meta.Name, "license": &meta.License, "description": &meta.Description}
	for line := range strings.SplitSeq(header[4:], "\n") {
		k, v, ok := strings.Cut(line, ": ")
		if !ok || fields[k] == nil || v == "" || strings.TrimSpace(v) != v || strings.ContainsAny(v, "\r\t#{}[]&*!|>\"'") || strings.Contains(v, ": ") {
			return meta, false
		}
		*fields[k] = v
		delete(fields, k)
	}
	meta.Body = rest
	return meta, len(fields) == 0 && validSkillName(meta.Name) && meta.validText()
}

const skillMedia = "application/vnd.hisuda.skill+zip"

type packageRef struct {
	ID  string `json:"version_id"`
	Sum string `json:"sha256"`
}

func (c *customers) packageBytes(ctx context.Context, ref packageRef) ([]byte, bool) {
	if c.volume == nil || !uuid.MatchString(ref.ID) {
		return nil, false
	}
	f, e := c.regular(ref.ID)
	if e != nil {
		return nil, false
	}
	defer f.Close()
	raw, e := io.ReadAll(io.LimitReader(f, (64<<10)+1))
	return raw, e == nil && ctx.Err() == nil && len(raw) <= 64<<10 && fmt.Sprintf("%x", sha256.Sum256(raw)) == ref.Sum
}

// 上传与导入分离。只对已提交版本解析，幂等键覆盖完整版本和内容。
func (c *customers) importSkill(w http.ResponseWriter, r *http.Request, token []byte) {
	var in struct {
		Version  int
		Scope    string
		Document string `json:"skill_id"`
		Revision int64  `json:"expected_revision"`
		packageRef
	}
	if !decode(w, r, &in, "version", "scope", "version_id", "sha256", "skill_id?", "expected_revision?") {
		return
	}
	if in.Version != 1 || in.Scope != "bot" && in.Scope != "user" || !uuid.MatchString(in.ID) || !hashPattern.MatchString(in.Sum) {
		reject(w, 422, "invalid_package")
		return
	}
	var ok bool
	ctx := r.Context()
	err := c.db.QueryRow(ctx, "select app.package_allowed($1,$2,$3)", token, in.ID, in.Sum).Scan(&ok)
	if err != nil {
		failure(w, err)
		return
	}
	if !ok {
		reject(w, 404, "not_found")
		return
	}
	raw, ok := c.packageBytes(ctx, in.packageRef)
	if !ok {
		reject(w, 409, "package_unavailable")
		return
	}
	entries := map[string]string{}
	meta, ok := parsePackage(ctx, raw, entries)
	if !ok {
		reject(w, 422, "invalid_package")
		return
	}
	var doc *string
	op := "create"
	if in.Document != "" || in.Revision != 0 {
		if !uuid.MatchString(in.Document) || in.Revision < 1 {
			reject(w, 422, "invalid_package")
			return
		}
		doc = &in.Document
		op = "version"
		meta.Revision = in.Revision
	}
	meta.Scope = in.Scope
	meta.Version = 1
	var out json.RawMessage
	err = c.db.QueryRow(ctx, "select app.change_skill($1,$2,$3,$4,$5::jsonb||jsonb_build_object('package',$6::jsonb))", token, r.Header.Get("Idempotency-Key"), doc, op, meta, map[string]any{"version_id": in.ID, "sha256": in.Sum, "entries": entries}).Scan(&out)
	if err != nil {
		failure(w, err)
		return
	}
	reply(w, 200, out)
}

// 仅在原 Box Effect 的派发租期内，复核源卷和批准的脚本。解释器只在 Guest 运行。
func (c *customers) skillScript(ctx context.Context, j boxDispatch, worker any) ([]byte, error) {
	var r struct {
		packageRef
		Code string
	}
	if e := c.db.QueryRow(ctx, "select app.box_script($1,$2,$3)", j.Effect, worker, j.Dispatch).Scan(&r); e != nil {
		return nil, e
	}
	if r.ID != "" {
		raw, ok := c.packageBytes(ctx, r.packageRef)
		entries := map[string]string{}
		if !ok {
			return nil, errInvalidFile
		}
		if _, ok = parsePackage(ctx, raw, entries); !ok || entries["scripts/run.py"] != r.Code {
			return nil, errInvalidFile
		}
	}
	if !validSkillText(r.Code, 3072) {
		return nil, errInvalidFile
	}
	return []byte(r.Code), nil
}
