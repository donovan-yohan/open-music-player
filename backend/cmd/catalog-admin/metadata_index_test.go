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

func TestTracklistsNeedTheirOwnPin(t *testing.T) {
	dir := t.TempDir()
	group := catalogtest.ReleaseGroup(1, "EP", catalogtest.Edition(1, "2026-02-13", "XW", catalogtest.Disc(1, "CD", catalogtest.Track(1, 1, nil))))
	feed := catalogtest.Feed(0, 20, catalog.Record{Identity: catalog.Identity{Kind: catalog.Album, MBID: catalogtest.GroupID(1), Title: "Harbour"}})
	tracklists := catalogtest.Tracklists(20, catalogtest.Exported(group)...)
	path, extra := filepath.Join(dir, "catalog.ndjson"), filepath.Join(dir, "tracklists.ndjson")
	for name, data := range map[string][]byte{path: feed, extra: tracklists} {
		if err := os.WriteFile(name, data, 0600); err != nil {
			t.Fatal(err)
		}
	}
	pin := func(data []byte) string { return fmt.Sprintf("%x", sha256.Sum256(data)) }
	build := func(name string, more ...string) (receipt metadataindex.Receipt, err error) {
		var out bytes.Buffer
		err = run(t.Context(), append([]string{"build-index", "-file", path, "-sha256", pin(feed), "-out", filepath.Join(dir, name)}, more...), func(string) string { return "" }, nil, &out)
		if err == nil {
			err = json.Unmarshal(out.Bytes(), &receipt)
		}
		return receipt, err
	}
	for _, wrong := range [][]string{{"-tracklists", extra}, {"-tracklists-sha256", pin(tracklists)}, {"-tracklists", extra, "-tracklists-sha256", pin(feed)}, {"-tracklists", "tracklists.ndjson", "-tracklists-sha256", pin(tracklists)}} {
		if _, err := build("wrong.sqlite", wrong...); err == nil {
			t.Fatalf("accepted %v", wrong)
		}
	}
	if receipt, err := build("with.sqlite", "-tracklists", extra, "-tracklists-sha256", pin(tracklists)); err != nil || receipt.Editions != 1 || receipt.Tracks != 1 || len(receipt.TracklistsSHA256) != 64 {
		t.Fatalf("%+v, %v", receipt, err)
	}
	if receipt, err := build("without.sqlite"); err != nil || receipt.Editions != 0 || receipt.TracklistsSHA256 != "" {
		t.Fatalf("%+v, %v", receipt, err)
	}
}
