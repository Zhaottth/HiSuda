package server

import (
	"errors"
	"io"
	"os"
	"path/filepath"
)

// The controlled free operation has no client-selected filename or content.
func probeRoot(path string) (*os.Root, error) {
	info, err := os.Lstat(path)
	if err != nil || !filepath.IsAbs(path) || !info.IsDir() || info.Mode().Perm()&0077 != 0 {
		return nil, errors.New("private_probe_directory_required")
	}
	root, err := os.OpenRoot(path)
	if err != nil {
		return nil, errors.New("probe_unavailable")
	}
	return root, nil
}

type operation struct {
	id         string
	generation int64
	proof      string
}

func (op operation) observed(dir *os.Root) bool {
	info, err := dir.Lstat(op.id)
	if err != nil || !info.Mode().IsRegular() || info.Size() != 64 {
		return false
	}
	f, err := dir.Open(op.id)
	if err != nil {
		return false
	}
	data, err := io.ReadAll(io.LimitReader(f, 65))
	return f.Close() == nil && err == nil && string(data) == op.proof
}
func (op operation) execute(dir *os.Root) bool {
	if !uuid.MatchString(op.id) || len(op.proof) != 64 {
		return false
	}
	f, err := dir.OpenFile(op.id, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return false
	}
	_, err = f.WriteString(op.proof)
	if err == nil {
		err = f.Sync()
	}
	return f.Close() == nil && err == nil && op.observed(dir)
}
