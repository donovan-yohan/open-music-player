package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
	"github.com/openmusicplayer/backend/internal/metadataindex"
)

func TestOfflineIndexNeedsPinnedInputsNotDatabaseAccess(t *testing.T) {
	dir := t.TempDir()
	path, out := filepath.Join(dir, "catalog.ndjson"), filepath.Join(dir, "new.sqlite")
	feed := catalogtest.Feed(0, 20, catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, MBID: "01000000-0000-4000-8000-000000000004", Title: "Storm"}})
	if err := os.WriteFile(path, feed, 0600); err != nil {
		t.Fatal(err)
	}
	noEnv := func(string) string { t.Fatal("read application configuration"); return "" }
	var buf bytes.Buffer
	build := []string{"build-index", "-file", path, "-out", out, "-sha256", strings.Repeat("0", 64)}
	if run(t.Context(), build, noEnv, nil, &buf) == nil {
		t.Fatal("accepted the wrong snapshot")
	}
	build[len(build)-1] = fmt.Sprintf("%x", sha256.Sum256(feed))
	if err := run(t.Context(), build, noEnv, nil, &buf); err != nil {
		t.Fatal(err)
	}
	var receipt metadataindex.Receipt
	if err := json.Unmarshal(buf.Bytes(), &receipt); err != nil || receipt.Artists != 1 || receipt.Sequence != 20 {
		t.Fatalf("invalid build receipt: %+v, %v", receipt, err)
	}
	var check bytes.Buffer
	verify := []string{"verify-index", "-file", out, "-sha256", receipt.SHA256}
	if err := run(t.Context(), verify, noEnv, nil, &check); err != nil || check.String() != buf.String() {
		t.Fatal("readback", err)
	}
	verify[len(verify)-1] = build[len(build)-1]
	if run(t.Context(), verify, noEnv, nil, &check) == nil {
		t.Fatal("confused export and index digests")
	}
}
