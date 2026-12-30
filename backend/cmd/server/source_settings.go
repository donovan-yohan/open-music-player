package main

import (
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/slskd"
)

// Let the adapter request its credential only after it has been enabled.
// Empty or ambiguous input goes through its ordinary invalid-key path, which
// never logs the path, the contents or the underlying filesystem error.
func mountedKey(getenv func(string) string, key string) func(string) string {
	return func(name string) string {
		value := getenv(name)
		if name != key {
			return value
		}
		path := getenv(key + "_FILE")
		if path == "" {
			return value
		}
		if value != "" || !filepath.IsAbs(path) || filepath.Clean(path) != path {
			return ""
		}
		info, err := os.Lstat(path)
		if err != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0037 != 0 || info.Size() < 1 || info.Size() > 257 {
			return ""
		}
		f, err := os.Open(path)
		if err != nil {
			return ""
		}
		defer f.Close()
		opened, err := f.Stat()
		if err != nil || !os.SameFile(info, opened) {
			return ""
		}
		data, err := io.ReadAll(io.LimitReader(f, 258))
		if err != nil || int64(len(data)) != info.Size() {
			return ""
		}
		return strings.TrimSuffix(string(data), "\n")
	}
}

func catalogPeers(getenv func(string) string) (*slskd.Client, map[uuid.UUID]bool, error) {
	client, err := slskd.NewFromEnv(mountedKey(getenv, "SOUNDQ_SLSKD_API_KEY"))
	if client == nil || err != nil {
		return nil, nil, err
	}
	invalid := errors.New("invalid SOUNDQ_SLSKD_ACCOUNT_IDS")
	accounts := make(map[uuid.UUID]bool)
	raw := getenv("SOUNDQ_SLSKD_ACCOUNT_IDS")
	if len(raw) > 2048 {
		return nil, nil, invalid
	}
	for value := range strings.SplitSeq(raw, ",") {
		id := strings.TrimSpace(value)
		if !catalog.ValidID(id) || len(accounts) >= 32 {
			return nil, nil, invalid
		}
		user := uuid.MustParse(id)
		if accounts[user] {
			return nil, nil, invalid
		}
		accounts[user] = true
	}
	return client, accounts, nil
}
