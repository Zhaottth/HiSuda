package server

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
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

// 每条记录随机 DEK，AAD 固定租户、用途、来源、版本。隔离 KEK 只由测试进程注入。
type envelope struct{ Data, Dek, IV []byte }

func gcmFor(key []byte) (cipher.AEAD, error) {
	b, e := aes.NewCipher(key)
	if e != nil {
		return nil, errScope
	}
	return cipher.NewGCM(b)
}
func (c *customers) sealRemote(aad, plain []byte) (envelope, error) {
	if c.remote.Key == [32]byte{} {
		return envelope{}, errScope
	}
	key := make([]byte, 32)
	rand.Read(key)
	defer clear(key)
	wrap, _ := gcmFor(c.remote.Key[:])
	body, _ := gcmFor(key)
	n, iv := make([]byte, 12), make([]byte, 12)
	rand.Read(n)
	rand.Read(iv)
	return envelope{body.Seal(nil, iv, plain, aad), wrap.Seal(n, n, key, aad), iv}, nil
}
func (c *customers) openRemote(aad []byte, v envelope) ([]byte, error) {
	if c.remote.Key == [32]byte{} || len(v.Dek) != 60 || len(v.IV) != 12 {
		return nil, errScope
	}
	wrap, _ := gcmFor(c.remote.Key[:])
	key, e := wrap.Open(nil, v.Dek[:12], v.Dek[12:], aad)
	if e != nil {
		return nil, errScope
	}
	defer clear(key)
	body, _ := gcmFor(key)
	return body.Open(nil, v.IV, v.Data, aad)
}
func (c *customers) packRemote(aad, value string) (string, error) {
	env, e := c.sealRemote([]byte(aad), []byte(value))
	if e != nil {
		return "", e
	}
	b, e := json.Marshal(env)
	return string(b), e
}
func (c *customers) unpackRemote(aad, value string) (string, error) {
	var env envelope
	if json.Unmarshal([]byte(value), &env) != nil {
		return "", errScope
	}
	b, e := c.openRemote([]byte(aad), env)
	defer clear(b)
	return string(b), e
}
