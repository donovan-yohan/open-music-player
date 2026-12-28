package main

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"hash"
	"io"
	"strings"
)

func validPin(pin string) bool {
	if len(pin) != sha256.Size*2 || pin != strings.ToLower(pin) {
		return false
	}
	_, err := hex.DecodeString(pin)
	return err == nil
}

// Feed.Read requires a clean EOF after the footer before publishing anything.
// Verify the operator's independent pin at that boundary, not after Import.
type pinnedExport struct {
	src  io.Reader
	hash hash.Hash
	pin  string
}

func pinExport(src io.Reader, pin string) io.Reader {
	return &pinnedExport{src: src, hash: sha256.New(), pin: pin}
}

func (r *pinnedExport) Read(p []byte) (int, error) {
	n, err := r.src.Read(p)
	r.hash.Write(p[:n])
	if err == io.EOF && hex.EncodeToString(r.hash.Sum(nil)) != r.pin {
		return n, errors.New("export digest mismatch")
	}
	return n, err
}
