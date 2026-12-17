package server

import (
	"context"
	"io"
	"path/filepath"
	"strings"

	"github.com/Zhaottth/HiSuda/internal/host"
	"github.com/Zhaottth/HiSuda/internal/runtime"
)

const officePrefix = "application/vnd.openxmlformats-officedocument."

var officeTypes = map[string]string{
	"pptx": officePrefix + "presentationml.presentation",
	"docx": officePrefix + "wordprocessingml.document",
	"xlsx": officePrefix + "spreadsheetml.sheet",
}

func officeMedia(name string) string {
	return officeTypes[strings.TrimPrefix(strings.ToLower(filepath.Ext(strings.TrimSpace(name))), ".")]
}

// 禁止把普通 ZIP、宏、伪后缀文本或嵌入对象当作可下载办公原件。
func scanOffice(ctx context.Context, in io.Reader, media string) error {
	for ext, m := range officeTypes {
		if media != m {
			continue
		}
		data, e := io.ReadAll(io.LimitReader(in, host.MaxBoxFile+1))
		if e != nil {
			return e
		}
		if runtime.CheckOffice(ctx, ext, data) != nil {
			return errInvalidFile
		}
		return nil
	}
	return errInvalidFile
}
