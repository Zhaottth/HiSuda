package runtime

import (
	"bytes"
	"context"
	"encoding/json"
	"encoding/json/jsontext"
	"errors"
	"strings"
)

type frameStream struct {
	key                       string
	partial                   []byte
	total                     int
	parts                     []string
	body                      strings.Builder
	opened, sealed, needTools bool
	revision                  int64
	commit                    func([]byte, int64) error
	failure                   error
}

var errNeedTools = errors.New("dm_tools_unavailable")
var errFrame = errors.New("invalid_public_frame")

func (p *frameStream) feed(delta ModelDelta) error {
	if p.failure != nil {
		return p.failure
	}
	b := []byte(delta.Text)
	p.total += len(b)
	if len(b) > 8192 || p.total > 65536 {
		p.failure = errFrame
		return errFrame
	}
	for len(b) > 0 {
		line, tail, complete := bytes.Cut(b, []byte{'\n'})
		if len(p.partial)+len(line) > 4096 {
			p.failure = errFrame
			return errFrame
		}
		p.partial = append(p.partial, line...)
		if !complete {
			break
		}
		if err := p.consume(bytes.TrimSuffix(p.partial, []byte{'\r'})); err != nil {
			p.failure = err
			return err
		}
		p.partial = p.partial[:0]
		b = tail
	}
	return nil
}

func (p *frameStream) consume(line []byte) error {
	var fields map[string]json.RawMessage
	if !jsontext.Value(line).IsValid() || bytes.ContainsRune(line, '\r') || json.Unmarshal(line, &fields) != nil {
		return errFrame
	}
	str := func(k string) string {
		var v string
		if json.Unmarshal(fields[k], &v) != nil || strings.ContainsRune(v, 0) {
			return ""
		}
		return v
	}
	number := func(k string) int {
		var v int
		if string(fields[k]) == "null" || json.Unmarshal(fields[k], &v) != nil {
			return -1
		}
		return v
	}
	if number("v") != 1 || str("capability") != "SendMessage" || str("stream_key") != p.key {
		return errFrame
	}
	duplicate := false
	switch str("op") {
	case "open":
		if len(fields) != 5 || str("content_kind") != "text" || p.needTools {
			return errFrame
		}
		duplicate = p.opened
		p.opened = true
	case "append":
		n, txt := number("segment_seq"), str("text")
		if len(fields) != 6 || !p.opened || p.needTools || txt == "" || n < 1 || n > len(p.parts)+1 || n > 128 {
			return errFrame
		}
		if n <= len(p.parts) {
			if p.parts[n-1] != txt {
				return errFrame
			}
			duplicate = true
		} else {
			if p.sealed || p.body.Len()+len(txt) > 16384 {
				return errFrame
			}
			p.parts = append(p.parts, txt)
			p.body.WriteString(txt)
		}
	case "seal":
		size := 5
		if raw, ok := fields["answered"]; ok {
			var ids []string
			if json.Unmarshal(raw, &ids) != nil || len(ids) == 0 {
				return errFrame
			}
			size++
		}
		if len(fields) != size || !p.opened || p.needTools || number("last_segment_seq") != len(p.parts) {
			return errFrame
		}
		duplicate = p.sealed
		p.sealed = true
	case "need_tools":
		if len(fields) != 4 || p.sealed || len(p.parts) != 0 {
			return errFrame
		}
		if p.needTools {
			return nil
		}
		p.needTools = true
	default:
		return errFrame
	}
	// The sink returns only after a committed acknowledgement.
	if err := p.commit(line, p.revision); err != nil {
		return err
	}
	if !duplicate {
		p.revision++
	}
	return nil
}

func (s *historyStore) publicStream(ctx context.Context, key string) *frameStream {
	return &frameStream{key: key, revision: 1, commit: func(line []byte, revision int64) error {
		var ack []byte
		err := s.pool.QueryRow(ctx, "select run.frame($1,$2,$3,$4,$5,$6)", s.run, s.worker, s.generation, key, line, revision).Scan(&ack)
		if err != nil {
			return dbFailure("frame_commit", err)
		}
		s.notify()
		return nil
	}}
}

func (p *frameStream) barrier(proof map[string]any) error {
	if p.failure != nil {
		return p.failure
	}
	if len(p.partial) != 0 || !p.sealed && !p.needTools {
		return errFrame
	}
	if p.needTools {
		return errNeedTools
	}
	proof["segments"] = len(p.parts)
	proof["digest"] = digest(p.body.String())
	return nil
}
