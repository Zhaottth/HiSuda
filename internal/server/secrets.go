package server

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"strings"

	"golang.org/x/crypto/argon2"
)

const passwordPrefix = "$argon2id$v=19$m=65536,t=3,p=1$"

func digest(s string) []byte { d := sha256.Sum256([]byte(s)); return d[:] }
func passwordProof(pass, record string, register bool) string {
	var salt [16]byte
	rand.Read(salt[:])
	enc := base64.RawStdEncoding
	if !register && strings.HasPrefix(record, passwordPrefix) {
		s, _, _ := strings.Cut(strings.TrimPrefix(record, passwordPrefix), "$")
		if b, e := enc.DecodeString(s); e == nil && len(b) == len(salt) {
			copy(salt[:], b)
		}
	}
	hash := argon2.IDKey([]byte(pass), salt[:], 3, 64*1024, 1, 32)
	phc := passwordPrefix + enc.EncodeToString(salt[:]) + "$" + enc.EncodeToString(hash)
	if register || subtle.ConstantTimeCompare([]byte(record), []byte(phc)) == 1 {
		return phc
	}
	return ""
}
