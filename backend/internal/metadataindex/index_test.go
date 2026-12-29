package metadataindex_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
	"github.com/openmusicplayer/backend/internal/metadataindex"
)

const (
	artist = "f708ef22-6403-4358-a962-cceffe724257"
	other  = "10000000-0000-4000-8000-000000000002"
	album  = "10000000-0000-4000-8000-000000000003"
	song   = "10000000-0000-4000-8000-000000000004"
	live   = "10000000-0000-4000-8000-000000000005"
)

func rows() []catalog.Record {
	return []catalog.Record{
		{Identity: catalog.Identity{Kind: catalog.Artist, MBID: artist, Title: "Hélice"}, Aliases: []string{"ひかり", "Paper Sun"}, Weight: 30},
		{Identity: catalog.Identity{Kind: catalog.Artist, MBID: other, Title: "Hélice", Version: "singer"}},
		{Identity: catalog.Identity{Kind: catalog.Album, MBID: album, Title: "Moon Landing", Artist: "Hélice", ArtistMBIDs: []string{artist}, ReleaseDate: "2025-12"}},
		{Identity: catalog.Identity{Kind: catalog.Song, MBID: live, Title: "Slow", Version: "live", Artist: "Hélice", ArtistMBIDs: []string{other}, ReleaseDate: "2025-12-31"}, Weight: 20},
		{Identity: catalog.Identity{Kind: catalog.Song, MBID: song, Title: "Slow", Artist: "Hélice & Fly", ArtistMBIDs: []string{other, artist}, AlbumMBID: album, Album: "Moon Landing", ReleaseDate: "2026-01-01", DurationMS: 176541}, SourceURLs: []string{"https://music.youtube.com/watch?v=abc123XYZ_9"}, Weight: 5},
	}
}

func snapshot(t *testing.T, data []catalog.Record) (string, *metadataindex.Index) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "public #1?.sqlite")
	feed := catalogtest.Feed(0, 8, data...)
	receipt, err := metadataindex.Build(t.Context(), path, bytes.NewReader(feed))
	if err != nil {
		t.Fatal(err)
	}
	file, err := os.ReadFile(path)
	if err != nil || receipt.SHA256 != fmt.Sprintf("%x", sha256.Sum256(file)) || receipt.Bytes != int64(len(file)) || bytes.Contains(file, []byte("music.youtube.com")) {
		t.Fatalf("unexpected artifact receipt or source data: %+v, %v", receipt, err)
	}
	if _, err := metadataindex.Verify(t.Context(), path, strings.Repeat("0", 64)); err == nil {
		t.Fatal("accepted a different artifact")
	}
	if verified, err := metadataindex.Verify(t.Context(), path, receipt.SHA256); err != nil || verified != receipt {
		t.Fatalf("verification: %+v, %v", verified, err)
	}
	idx, err := metadataindex.Open(t.Context(), path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { idx.Close() })
	if idx.Info().Sequence != 8 || idx.Info().Count != int64(len(data)) || !idx.Info().AsOf.Equal(time.Date(2026, 1, 1, 8, 0, 0, 0, time.UTC)) {
		t.Fatalf("watermark: %+v", idx.Info())
	}
	return path, idx
}

func TestIndexVerificationPreservesCancellation(t *testing.T) {
	path, _ := snapshot(t, rows())
	file, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := metadataindex.Verify(ctx, path, fmt.Sprintf("%x", sha256.Sum256(file))); !errors.Is(err, context.Canceled) {
		t.Fatalf("verification lost cancellation: %v", err)
	}
}

func TestSnapshotSearchAndReleaseEvidence(t *testing.T) {
	path, idx := snapshot(t, rows())
	for _, tc := range []struct{ kind, query, id string }{
		{"artist", "helice", artist}, {"artist", "Helcie", artist}, {"artist", "𝙃𝙀𝙇𝙄𝘾𝙀", artist}, {"artist", "Paper Sun", artist},
		{"artist", "hikari", artist}, {"album", "helice moon landing", album}, {"album", "Moon Land", album},
		{"song", "slow", song}, {"song", "Slow live", live}, {"song", "Fly Slow", song},
	} {
		page, err := idx.Search(t.Context(), tc.kind, tc.query, 10, 0)
		if err != nil || len(page.Rows) == 0 || page.Rows[0].MBID != tc.id || len(page.Rows[0].SourceURLs) != 0 {
			t.Errorf("%s/%q: got %+v, %v", tc.kind, tc.query, page, err)
		}
	}
	for _, text := range []string{"Moon Landing", `nomatch" OR helice*`, "missing AND helice"} {
		p, err := idx.Search(t.Context(), "artist", text, 8, 0)
		if err != nil || len(p.Rows) != 0 {
			t.Fatalf("%q leaked a different query or family: %+v, %v", text, p, err)
		}
	}
	page, err := idx.Search(t.Context(), "artist", "helice", 1, 0)
	if err != nil || !page.More || len(page.Rows) != 1 || page.Rows[0].MBID != artist {
		t.Fatalf("first page: %+v, %v", page, err)
	}
	page, err = idx.Search(t.Context(), "artist", "helice", 1, 1)
	if err != nil || page.More || len(page.Rows) != 1 || page.Rows[0].MBID != other {
		t.Fatalf("second page: %+v, %v", page, err)
	}
	day := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	for _, ids := range [][]string{{artist}, {artist, other}} {
		recent, err := idx.Recent(t.Context(), ids, day.AddDate(0, 0, -30), day, 1)
		if err != nil || len(recent.Rows) != 1 || recent.More != (len(ids) == 2) {
			t.Fatalf("recent %v: %+v, %v", ids, recent, err)
		}
		r := recent.Rows[0]
		if r.MBID != song || r.AlbumMBID != album || r.DurationMS != 176541 || r.ReleaseDate != "2026-01-01" || !slices.Equal(r.ArtistMBIDs, []string{other, artist}) {
			t.Fatalf("lost or invented recording evidence: %+v", r)
		}
	}
	got, err := idx.Recent(t.Context(), []string{artist}, day.AddDate(0, 0, -30), day.AddDate(0, 0, -1), 5)
	if err != nil || len(got.Rows) != 0 {
		t.Fatal("included a future release or a namesake", got, err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := idx.Search(ctx, "song", "Slow", 1, 0); !errors.Is(err, context.Canceled) {
		t.Fatalf("lost caller cancellation: %v", err)
	}
	if _, err := idx.Recent(ctx, []string{artist}, day, day, 1); !errors.Is(err, context.Canceled) {
		t.Fatalf("lost caller cancellation: %v", err)
	}
	if entries, err := os.ReadDir(filepath.Dir(path)); err != nil || len(entries) != 1 {
		t.Fatalf("unexpected sidecar files: %v %v", entries, err)
	}
}

func TestIncompleteOrDuplicateInputCannotReplaceAnIndex(t *testing.T) {
	path, idx := snapshot(t, rows())
	good := catalogtest.Feed(0, 9, rows()...)
	if _, err := metadataindex.Build(t.Context(), path, bytes.NewReader(good)); err == nil {
		t.Fatal("overwrote the serving generation")
	}
	for _, bad := range [][]byte{
		good[:len(good)-2], append(slices.Clone(good), 'x'), bytes.Replace(good, []byte("Slow"), []byte("Fast"), 1),
		catalogtest.Feed(8, 9, rows()...), catalogtest.Feed(0, 9, append(rows(), rows()[0])...),
	} {
		out := filepath.Join(filepath.Dir(path), "new.sqlite")
		if _, err := metadataindex.Build(t.Context(), out, bytes.NewReader(bad)); err == nil {
			t.Fatal("accepted invalid snapshot")
		}
		if _, err := os.Stat(out); !errors.Is(err, os.ErrNotExist) {
			t.Fatal("published incomplete output")
		}
	}
	p, err := idx.Search(t.Context(), "song", "Slow", 2, 0)
	if err != nil || len(p.Rows) != 2 || idx.Info().Sequence != 8 {
		t.Fatalf("last good index lost: %+v, %v", p, err)
	}
	if entries, _ := os.ReadDir(filepath.Dir(path)); len(entries) != 1 {
		t.Fatalf("left staged data: %v", entries)
	}
}

func TestArtistTitlesScopePrecedesLimit(t *testing.T) {
	data := rows()
	for i := range 525 {
		data = append(data, catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, Title: "Slow", Artist: "Hélice",
			ArtistMBIDs: []string{other}, MBID: fmt.Sprintf("eeeeeeee-0000-4000-8000-%012d", i)}, Weight: 500})
	}
	_, idx := snapshot(t, data)
	name, err := idx.ArtistName(t.Context(), artist)
	if err != nil || name != "Hélice" {
		t.Fatalf("missing canonical artist: %q %v", name, err)
	}
	for _, tc := range []struct{ kind, query, id string }{{"song", "slow", song}, {"album", "Moon", album}} {
		p, err := idx.ArtistTitles(t.Context(), artist, tc.kind, tc.query, 20)
		if err != nil || len(p.Rows) != 1 || p.Rows[0].MBID != tc.id || p.More {
			t.Fatalf("scoped %s: %+v %v", tc.kind, p, err)
		}
	}
	for _, text := range []string{"helice", "slow live", "fly"} {
		p, err := idx.ArtistTitles(t.Context(), artist, "song", text, 20)
		if err != nil || len(p.Rows) != 0 {
			t.Fatalf("credit or namesake matched %q: %+v %v", text, p, err)
		}
	}
}

func TestSealedIndexExcludesSparePages(t *testing.T) {
	// Distinct aliases create multiple posting segments. Their merge should
	// not leave unoccupied pages in the file that gets copied to the server.
	data := rows()
	for i := range 96 {
		r := catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, MBID: fmt.Sprintf("eeeeeeee-0000-4000-8000-%012d", i), Title: fmt.Sprintf("Artist %d", i)}}
		for j := range 96 {
			r.Aliases = append(r.Aliases, fmt.Sprintf("%04d%04d%s", i, j, strings.Repeat("a", 125)))
		}
		data = append(data, r)
	}
	path, _ := snapshot(t, data)
	u := url.URL{Scheme: "file", Path: filepath.ToSlash(path), RawQuery: "mode=ro&immutable=1"}
	db, err := sql.Open("sqlite", u.String())
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	var spare int
	if err := db.QueryRowContext(t.Context(), "PRAGMA freelist_count").Scan(&spare); err != nil || spare != 0 {
		t.Fatalf("sealed file contains %d spare pages: %v", spare, err)
	}
}
