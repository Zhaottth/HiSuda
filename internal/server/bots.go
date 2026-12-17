package server

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"image/jpeg"
	"net/http"
	"regexp"
	"strconv"
	"strings"
)

var uuid = regexp.MustCompile("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")

func (c *customers) bots(w http.ResponseWriter, r *http.Request, token []byte) {
	parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/"), "/")
	if len(parts) >= 4 && parts[0] == "api" && parts[1] == "bots" && uuid.MatchString(parts[2]) && parts[3] == "avatar" {
		c.avatar(w, r, token, parts)
		return
	}
	var data json.RawMessage
	var err error
	switch {
	case r.Method == "POST" && len(parts) == 4 && parts[0] == "api" && parts[1] == "bots" && uuid.MatchString(parts[2]) && parts[3] == "lifecycle":
		var in struct {
			Version  int
			Action   string
			Expected int64 `json:"expected_revision"`
		}
		if !decode(w, r, &in, "version", "action", "expected_revision") {
			return
		}
		if in.Version != 1 || in.Expected < 1 || in.Action == "" {
			reject(w, 422, "invalid_change")
			return
		}
		// 账户、成员、状态、原键和权限都由同一个产品事务校验。
		err = c.control.QueryRow(r.Context(), "select app.change_bot($1,$2,$3,$4,$5)", token, parts[2], r.Header.Get("Idempotency-Key"), in.Action, in.Expected).Scan(&data)
		if err != nil {
			failure(w, err)
			return
		}
		reply(w, 200, data)
	case r.Method == "GET" && (r.URL.Path == "/api/bots" || strings.HasPrefix(r.URL.Path, "/api/bots/")):
		var id any
		if r.URL.Path != "/api/bots" {
			s := strings.TrimPrefix(r.URL.Path, "/api/bots/")
			if !uuid.MatchString(s) {
				reject(w, 404, "not_found")
				return
			}
			id = s
		}
		err = c.db.QueryRow(r.Context(), "select app.customer_bots($1,$2)", token, id).Scan(&data)
		if err != nil {
			failure(w, err)
			return
		}
		reply(w, 200, map[string]any{"version": 1, "bots": data})
	case r.Method == "POST" && r.URL.Path == "/api/bots":
		var in struct {
			Version int
			Name    string
		}
		if !decode(w, r, &in, "version", "name") {
			return
		}
		if in.Version != 1 {
			reject(w, 422, "invalid_version")
			return
		}
		err = c.db.QueryRow(r.Context(), "select app.create_bot($1,$2,$3)", token, r.Header.Get("Idempotency-Key"), strings.TrimSpace(in.Name)).Scan(&data)
		if err != nil {
			failure(w, err)
			return
		}
		reply(w, 201, map[string]any{"version": 1, "bot": data})
	default:
		reject(w, 404, "not_found")
	}
}

var avatarStyle = regexp.MustCompile("^(圆角方形|苏打饼干|圆形|柔方形|胶囊|正六边形|圆角三角|圆角菱形|拱门|竖胶囊|圆角梯形|扁椭圆)/(石墨黑|可可棕|莓果红|珊瑚橙|麦芽金|柠檬黄|海松绿|深湖青|晴空蓝|鸢尾紫|玫红|雨雾灰)$")
var imageDigest = regexp.MustCompile("^[0-9a-f]{64}$")

func (c *customers) avatar(w http.ResponseWriter, r *http.Request, token []byte, parts []string) {
	if len(parts) == 5 && r.Method == "GET" && imageDigest.MatchString(parts[4]) {
		var photo []byte
		if err := c.db.QueryRow(r.Context(), "select app.avatar_image($1,$2,$3)", token, parts[2], parts[4]).Scan(&photo); err != nil {
			failure(w, err)
			return
		}
		w.Header().Set("Content-Type", "image/jpeg")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Cross-Origin-Resource-Policy", "same-origin")
		w.Header().Set("Content-Length", strconv.Itoa(len(photo)))
		if _, err := w.Write(photo); err != nil {
			return
		}
		return
	}
	if len(parts) != 4 || r.Method != "PATCH" {
		reject(w, 404, "not_found")
		return
	}
	var in struct {
		Version  int
		Expected int64 `json:"expected_revision"`
		Style    string
		Photo    string
	}
	// Empty photo explicitly selects a built-in avatar. Missing fields never clear a photo.
	if !decodeLimit(w, r, &in, 90*1024, "version", "expected_revision", "style", "photo") {
		return
	}
	photo, err := base64.StdEncoding.Strict().DecodeString(in.Photo)
	if in.Version != 1 || in.Expected < 1 || !avatarStyle.MatchString(in.Style) || err != nil || len(photo) > 65536 || strings.ContainsAny(in.Photo, "\r\n") {
		reject(w, 422, "invalid_avatar")
		return
	}
	var image []byte
	if len(photo) > 0 {
		// Inspect dimensions before allocating a raster. Strip metadata and trailing bytes.
		cfg, err := jpeg.DecodeConfig(bytes.NewReader(photo))
		if err != nil || cfg.Width != 192 || cfg.Height != 192 {
			reject(w, 422, "invalid_thumbnail")
			return
		}
		pixels, err := jpeg.Decode(bytes.NewReader(photo))
		if err != nil {
			reject(w, 422, "invalid_thumbnail")
			return
		}
		var out bytes.Buffer
		if err = jpeg.Encode(&out, pixels, &jpeg.Options{Quality: 90}); err != nil || out.Len() > 65536 {
			reject(w, 422, "invalid_thumbnail")
			return
		}
		image = out.Bytes()
	}
	var result json.RawMessage
	if err := c.db.QueryRow(r.Context(), "select app.set_avatar($1,$2,$3,$4,$5,$6)", token, parts[2], r.Header.Get("Idempotency-Key"), in.Expected, in.Style, image).Scan(&result); err != nil {
		failure(w, err)
		return
	}
	reply(w, 200, result)
}
