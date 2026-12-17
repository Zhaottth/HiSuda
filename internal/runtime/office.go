package runtime

import (
	"archive/zip"
	"bytes"
	"context"
	"embed"
	"encoding/json"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"
)

// 只用随制品固化的空白模板，不加载客户脚本、宏或外链。
//
//go:embed office/report.*
var officeTemplates embed.FS
var slotName = regexp.MustCompile(`\{\{([1-8]_(?:title|a|b|c|d|note|source))\}\}`)
var errOffice = errors.New("invalid_office_file")

func officeSpec() ToolSpec {
	input := `{"type":"object","properties":{"version_id":{"type":"string"},"sha256":{"type":"string"}},"required":["version_id","sha256"],"additionalProperties":false}`
	output := `{"type":"object","required":["version_id","sha256","class"]}`
	return ToolSpec{Name: "office", Version: "1", Scope: "box.work", Target: "headless", Executor: "product", SideEffectClass: "file", Metering: "box", Timeout: 10 * time.Second, Cancel: true, Query: true, InputSchema: input, OutputSchema: output, SchemaDigest: digest(input + "\n" + output), Description: "Fill approved report templates from an immutable input version."}
}

// OfficeInput 的字节经原卷提交并按摘要只读挂载，正文绝不拼入命令。
func OfficeInput(purpose string, values map[string]string) ([]byte, error) {
	if _, ok := WorkSpec(purpose, "office"); !ok {
		return nil, errOffice
	}
	templates := map[string][]byte{}
	seen := map[string]bool{}
	for _, ext := range []string{"pptx", "docx", "xlsx"} {
		b, e := officeTemplates.ReadFile("office/report." + ext)
		if e != nil {
			return nil, e
		}
		templates[ext] = b
		z, e := zip.NewReader(bytes.NewReader(b), int64(len(b)))
		if e != nil {
			return nil, e
		}
		for _, f := range z.File {
			data, e := readPart(f)
			if e != nil {
				return nil, e
			}
			for _, m := range slotName.FindAllSubmatch(data, -1) {
				k := string(m[1])
				v := values[k]
				seen[k] = true
				if strings.TrimSpace(v) == "" || !utf8.ValidString(v) || len(v) > 1200 || strings.ContainsAny(v, "{}") || strings.IndexFunc(v, func(r rune) bool { return r < 32 || r == 0xfffe || r == 0xffff }) >= 0 {
					return nil, errOffice
				}
			}
		}
	}
	if len(seen) != len(values) {
		return nil, errOffice
	}
	return json.Marshal(map[string]any{"values": values, "templates": templates})
}

// 模板填入固定的 OOXML 文本节点，所有计算留在已授权的无头 Box。
// 先验输入摘要和三个产物，再允许 save。失败不覆盖工作区中的旧成品。
func OfficeCommand(purpose string, input []byte) (string, error) {
	if _, ok := WorkSpec(purpose, "office"); !ok || len(input) == 0 || len(input) > 1<<20 {
		return "", errOffice
	}
	// 不接受调用方替换模板或额外夹带字段。脚本只消费同一份规范化输入。
	var src struct{ Values map[string]string }
	if json.Unmarshal(input, &src) != nil {
		return "", errOffice
	}
	want, err := OfficeInput(purpose, src.Values)
	if err != nil || !bytes.Equal(input, want) {
		return "", errOffice
	}
	return fmt.Sprintf(`python3 -I - <<'PY'
import base64,hashlib,html,io,json,os,re,zipfile,xml.etree.ElementTree as ET
raw=open('input/office.json','rb').read()
if hashlib.sha256(raw).hexdigest()!='%s': raise ValueError('input')
job=json.loads(raw)
def fill(match):
    return html.escape(job['values'][match[1].decode()],quote=False).encode()
os.mkdir('office')
proof={}
for ext in ('pptx','docx','xlsx'):
    name='office/report.'+ext
    src=io.BytesIO(base64.b64decode(job['templates'][ext],validate=True))
    with zipfile.ZipFile(src) as z,zipfile.ZipFile(name,'x') as out:
        for k in z.namelist():
            b=z.read(k)
            if k.endswith('.xml'):
                b=re.sub(rb'\{\{([1-8]_[a-z]+)\}\}',fill,b)
                ET.fromstring(b)
            out.writestr(zipfile.ZipInfo(k),b,compress_type=zipfile.ZIP_DEFLATED)
    with zipfile.ZipFile(name) as z:
        if z.testzip(): raise ValueError('crc')
    proof[ext]=hashlib.sha256(open(name,'rb').read()).hexdigest()
print(json.dumps(proof))
PY`, digest(string(input))), nil
}

func readPart(part *zip.File) ([]byte, error) {
	r, e := part.Open()
	if e != nil {
		return nil, e
	}
	defer r.Close()
	b, e := io.ReadAll(io.LimitReader(r, 2<<20))
	if e != nil || len(b) >= 2<<20 {
		return nil, errOffice
	}
	return b, nil
}

// 只允许替换模板的文字。文件清单、关系、布局及其余字节必须完全相符。
func CheckOffice(ctx context.Context, ext string, data []byte) error {
	if ext != "pptx" && ext != "docx" && ext != "xlsx" || len(data) > 1<<20 {
		return errOffice
	}
	tpl, e := officeTemplates.ReadFile("office/report." + ext)
	if e != nil {
		return e
	}
	ref, e := zip.NewReader(bytes.NewReader(tpl), int64(len(tpl)))
	if e != nil {
		return e
	}
	z, e := zip.NewReader(bytes.NewReader(data), int64(len(data)))
	if e != nil || len(z.File) != len(ref.File) || z.Comment != "" || !bytes.HasPrefix(data, []byte("PK\x03\x04")) {
		return errOffice
	}
	for i, f := range z.File {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		src := ref.File[i]
		if f.Name != src.Name || !f.Mode().IsRegular() || f.UncompressedSize64 > src.UncompressedSize64+65536 || f.Method != zip.Deflate || len(f.Extra) > 0 || f.Comment != "" {
			return errOffice
		}
		want, e := readPart(src)
		if e != nil {
			return e
		}
		got, e := readPart(f)
		if e != nil {
			return e
		}
		for {
			loc := slotName.FindIndex(want)
			if loc == nil {
				break
			}
			if !bytes.HasPrefix(got, want[:loc[0]]) {
				return errOffice
			}
			got = got[loc[0]:]
			want = want[loc[1]:]
			end := bytes.IndexByte(got, '<')
			if end <= 0 || end > 6000 || bytes.ContainsAny(got[:end], "{}") {
				return errOffice
			}
			var v string
			if xml.Unmarshal([]byte("<t>"+string(got[:end])+"</t>"), &v) != nil || strings.TrimSpace(v) == "" {
				return errOffice
			}
			got = got[end:]
		}
		if !bytes.Equal(want, got) {
			return errOffice
		}
	}
	return nil
}
