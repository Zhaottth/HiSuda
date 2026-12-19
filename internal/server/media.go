package server

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/Zhaottth/HiSuda/internal/host"
	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/runtime/providers"
)

type demoClip struct {
	Video, Keyframe []byte
	Frames          int
}

func sumMedia(b []byte) string { return fmt.Sprintf("%x", sha256.Sum256(b)) }
func (c *customers) demo(w http.ResponseWriter, r *http.Request, tok []byte, id string) {
	var in struct {
		Version, Seconds           int
		Epoch                      int64
		Recording, Action, Surface string
	}
	if r.Method != "POST" || c.boxes == nil || c.boxes.draining || c.volume == nil {
		reject(w, 503, "recording_unavailable")
		return
	}
	if !decode(w, r, &in, "version", "seconds", "epoch", "recording", "action", "surface") {
		return
	}
	if in.Version != 1 || in.Surface != "X11:18" || in.Seconds != 30 || in.Epoch < 1 || in.Action != "record" && !uuid.MatchString(in.Recording) {
		reject(w, 422, "scope_required")
		return
	}
	var rid any
	if in.Recording != "" {
		rid = in.Recording
	}
	ctx := r.Context()
	var g struct {
		deskGrant
		ID, Video, Request string
		Digest             string `json:"frame_digest"`
	}
	call := func(ctx context.Context, op string, data any) (json.RawMessage, error) {
		var out json.RawMessage
		err := c.db.QueryRow(ctx, "select app.demo($1,$2,$3,$4,$5,$6)", tok, id, in.Epoch, op, rid, data).Scan(&out)
		return out, err
	}
	switch in.Action {
	case "record", "preview", "save", "discard":
	case "learn":
		if os.Getenv("HISUDA_DEMO_MODEL") != "local:demo" {
			reject(w, 503, "vision_unavailable")
			return
		}
	default:
		reject(w, 422, "invalid_action")
		return
	}
	raw, err := call(ctx, in.Action, nil)
	if err != nil {
		failure(w, err)
		return
	}
	if json.Unmarshal(raw, &g) != nil || g.ID == "" {
		reject(w, 503, "recording_unconfirmed")
		return
	}
	rid = g.ID
	if in.Action == "save" || in.Action == "learn" {
		item, ok := c.demos.Load(g.ID)
		if !ok {
			reject(w, 409, "preview_expired")
			return
		}
		clip := item.(demoClip)
		if in.Action == "save" {
			result, e := c.demoFile(ctx, tok, g.ID, "video/mp4", "demo.mp4", clip.Video)
			if e != nil {
				failure(w, e)
				return
			}
			result["frames"] = clip.Frames
			result["keyframe"] = sumMedia(clip.Keyframe)
			result["surface"] = in.Surface
			if _, e = call(ctx, "save", result); e != nil {
				failure(w, e)
				return
			}
			reply(w, 200, map[string]any{"VersionID": result["version_id"], "File": result["file_id"], "SHA256": result["sha256"]})
			return
		}
		defer c.demos.Delete(g.ID)
		if g.Digest != sumMedia(clip.Keyframe) {
			reject(w, 409, "frame_changed")
			return
		}
		model := providers.DesktopVision{Check: func(check context.Context, s runtime.ModelSpec) bool {
			_, e := call(check, "verify", nil)
			return e == nil && s.RequestID == g.Request
		}}
		prompt := "/no_think Identify the color of the large solid rectangle on the white panel. Give a reusable one-sentence safe instruction to select that rectangle by color, only if unique. Include its color. No coordinates. Under 25 words."
		spec := runtime.ModelSpec{Purpose: "work", ModelRef: "qwen4-35b-a3b", Account: "local:demo", ModelConfigVersion: "demo.v1", RootID: g.ID, RunID: g.ID, RequestID: g.Request, SourceSnapshotRef: g.Video, InputIDs: []string{g.Video}, OutputLimit: 256, Deadline: time.Now().Add(75 * time.Second), OutputMode: "text", Observation: &runtime.ScreenObservation{Device: id, Epoch: in.Epoch, Sequence: 1, PNG: clip.Keyframe}, Messages: []runtime.Message{{Role: "user", Content: prompt}}}
		end, e := runtime.RunVisualTurn(ctx, model, spec)
		usage := map[string]any{"model": spec.ModelRef, "purpose": "work", "request": g.Request, "receipt": end.ProviderRequestID, "tokens": end.Usage}
		// 先记收据，失败只允许核账，不能再生成第二个请求。
		persist, stop := context.WithTimeout(context.WithoutCancel(ctx), 2*time.Second)
		defer stop()
		var saved bool
		if err := c.db.QueryRow(persist, "select app.demo_receipt($1,$2,$3)", g.ID, g.Request, usage).Scan(&saved); err != nil || !saved {
			reject(w, 503, "receipt_unconfirmed")
			return
		}
		if e != nil || end.Usage.State != "confirmed" || !validSkillText(end.Text, 2048) {
			reject(w, 503, "vision_unconfirmed")
			return
		}
		draft := skillInput{Version: 1, Name: "demo-" + g.ID[:16], License: "private", Description: "示范草稿，请核对目标和停止条件", Scope: "bot", Body: end.Text}
		// 模型只能选择经审阅的语义步骤，脚本是固定校验器，不执行模型文本。
		if !strings.Contains(strings.ToLower(end.Text), "blue") {
			reject(w, 409, "review_required")
			return
		}
		var buf bytes.Buffer
		z := zip.NewWriter(&buf)
		md, err := z.Create("SKILL.md")
		if err != nil {
			failure(w, err)
			return
		}
		fmt.Fprintf(md, "---\nname: %s\ndescription: %s\nlicense: private\n---\n%s\n", draft.Name, draft.Description, draft.Body)
		script, err := z.Create("scripts/run.py")
		if err != nil {
			failure(w, err)
			return
		}
		_, err = script.Write([]byte(demoTrial))
		if err != nil || z.Close() != nil {
			reject(w, 503, "package_unconfirmed")
			return
		}
		entries := map[string]string{}
		if _, ok := parsePackage(ctx, buf.Bytes(), entries); !ok {
			reject(w, 422, "invalid_package")
			return
		}
		src, e := c.demoFile(ctx, tok, "pack."+g.ID, skillMedia, "demo.zip", buf.Bytes())
		if e != nil {
			failure(w, e)
			return
		}
		pack := map[string]any{"version_id": src["version_id"], "sha256": src["sha256"], "entries": entries}
		var fields map[string]any
		doc, _ := json.Marshal(draft)
		_ = json.Unmarshal(doc, &fields)
		fields["package"] = pack
		out, e := call(ctx, "draft", map[string]any{"skill": fields, "usage": usage})
		if e != nil {
			failure(w, e)
			return
		}
		var header map[string]any
		if json.Unmarshal(out, &header) != nil {
			reject(w, 503, "draft_unconfirmed")
			return
		}
		header["body"] = draft.Body
		reply(w, 200, header)
		return
	}
	raw, err = c.boxes.desktop(ctx, g.deskGrant, host.Desktop{Action: in.Action})
	var clip demoClip
	if err != nil || json.Unmarshal(raw, &clip) != nil {
		reject(w, 503, "recording_unconfirmed")
		return
	}
	if in.Action == "preview" {
		if clip.Frames < 2 || len(clip.Video) == 0 || len(clip.Keyframe) == 0 {
			reject(w, 409, "empty_recording")
			return
		}
		c.demos.Store(g.ID, clip)
		time.AfterFunc(90*time.Second, func() { c.demos.Delete(g.ID) })
		reply(w, 200, map[string]any{"id": g.ID, "video": clip.Video, "frames": clip.Frames})
		return
	}
	if in.Action == "discard" {
		c.demos.Delete(g.ID)
	}
	reply(w, 200, map[string]any{"id": g.ID})
}

// 单分片，沿用同一卷和文件提交事务。未知时只按原键查版本。
func (c *customers) demoFile(ctx context.Context, tok []byte, key, media, name string, data []byte) (map[string]any, error) {
	if len(data) == 0 || len(data) > 65536 {
		return nil, errInvalidFile
	}
	p := fileProof{SHA: sumMedia(data), Bytes: int64(len(data)), Media: media}
	begin, e := c.upload(ctx, tok, "begin", key, nil, map[string]any{"name": name, "media_type": media, "bytes": len(data), "sha256": p.SHA})
	var ref struct {
		ID string `json:"upload_id"`
	}
	if e != nil {
		return nil, e
	}
	if json.Unmarshal(begin, &ref) != nil || !uuid.MatchString(ref.ID) {
		return nil, errors.New("missing_upload")
	}
	chunk := filePart{Bytes: p.Bytes, SHA: p.SHA}
	e = c.persist(ctx, partName(ref.ID, chunk), func(f *os.File) error { _, e := f.Write(data); return e })
	if e != nil {
		return nil, e
	}
	if _, e = c.upload(ctx, tok, "chunk", "", ref.ID, chunk); e != nil {
		return nil, e
	}
	if e = c.assemble(ctx, ref.ID, uploadState{fileProof: p, Parts: map[string]filePart{"0": chunk}}); e != nil {
		return nil, e
	}
	raw, e := c.upload(ctx, tok, "complete", key, ref.ID, p)
	if e != nil {
		return nil, e
	}
	var result map[string]any
	if json.Unmarshal(raw, &result) != nil || result["version_id"] != ref.ID || result["sha256"] != p.SHA {
		return nil, errInvalidFile
	}
	c.cleanupParts(ref.ID, false)
	return result, nil
}

// 试跑只校验步骤选择条件，不重放输入。遇到歧义直接停止。
const demoTrial = `def choose(items):
    matches = [item["id"] for item in items if item["color"]=="blue" and item["visible"] and item["enabled"]]
    if len(matches)!=1: return None
    return matches[0]
for size in [(960,540),(1920,1080)]:
    target=dict(id=str(size),color="blue",visible=True,enabled=True)
    other=dict(target,color="red",id="other")
    assert choose([other,target])==str(size)
    assert choose([dict(target,enabled=False)]) is None
    assert choose([target,target]) is None
print("verified")
`
