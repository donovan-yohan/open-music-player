package metadataindex_test

import (
	"bytes"
	"context"
	"database/sql"
	"errors"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	ct "github.com/openmusicplayer/backend/internal/catalog/catalogtest"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
)

func albumRows(groups ...ct.Object) (rows []catalog.Record) {
	for _, g := range groups {
		rows = append(rows, catalog.Record{Identity: catalog.Identity{Kind: catalog.Album, MBID: g["id"].(string), Title: g["title"].(string), Artist: "Act", ArtistMBIDs: []string{artist}}})
	}
	return append(rows, catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: song, Title: "Harbour", Artist: "Act", ArtistMBIDs: []string{artist}}})
}

// withTracklists builds a file from the groups and opens it.
func withTracklists(t *testing.T, groups []ct.Object, more ...string) (string, *metadataindex.Index) {
	t.Helper()
	var rows []string
	for _, g := range groups {
		rows = append(rows, ct.Exported(g)...)
	}
	path := filepath.Join(t.TempDir(), "music.sqlite")
	receipt, err := metadataindex.BuildWithTracklists(t.Context(), path, bytes.NewReader(ct.Feed(0, 8, albumRows(groups...)...)), bytes.NewReader(ct.Tracklists(8, append(rows, more...)...)))
	if err != nil {
		t.Fatal(err)
	}
	if verified, err := metadataindex.Verify(t.Context(), path, receipt.SHA256); err != nil || verified != receipt {
		t.Fatalf("verification: %+v, %v; built %+v", verified, err, receipt)
	}
	return path, open(t, path)
}

func open(t *testing.T, path string) *metadataindex.Index {
	t.Helper()
	idx, err := metadataindex.Open(t.Context(), path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { idx.Close() })
	return idx
}

func TestStoredReleases(t *testing.T) {
	crowded := ct.ReleaseGroup(4, "")
	for n := range 300 {
		crowded["releases"] = append(crowded["releases"].([]ct.Object), ct.Edition(400+n, fmt.Sprintf("2001-01-%02d", 1+n/20), "US", ct.Disc(1, "CD", ct.Track(1, n+1, nil))))
	}
	boxSet := ct.Edition(3, "1998-05", "DE")
	for n := 1; n <= 100; n++ {
		boxSet["media"] = append(boxSet["media"].([]any), ct.Disc(n, "CD", ct.Track(1, n, nil), ct.Track(2, n, nil)))
	}
	_, idx := withTracklists(t, []ct.Object{
		ct.ReleaseGroup(1, "EP", ct.Edition(1, "2026-02-13", "XW", ct.Disc(1, "CD", ct.Track(1, 1, nil)))), ct.ReleaseGroup(3, "Album", boxSet), crowded,
		ct.ReleaseGroup(5, "Single", ct.Edition(8, "2026-01-01", ""), ct.Edition(7, "2026-01-02", ""), ct.Edition(5, "2026-01-03", "")), ct.ReleaseGroup(6, "Other"),
	})
	if info := idx.Info(); info.Editions != 305 || info.Tracks != 1+200+300 || info.Albums != 5 {
		t.Fatalf("counts: %+v", info)
	}
	browse := func(group, limit, offset int) *musicbrainz.DiscoverBrowsePage[musicbrainz.DiscoverEdition] {
		t.Helper()
		page, err := idx.BrowseReleaseGroupEditions(t.Context(), uuid.MustParse(ct.GroupID(group)), limit, offset)
		if err != nil || page.IndexAsOf == nil || !page.IndexAsOf.Equal(idx.Info().AsOf) || page.Limit != limit || page.Offset != offset {
			t.Fatalf("group %d: %+v, %v", group, page, err)
		}
		return page
	}
	// Hundreds of editions come as MusicBrainz sends them, a page at a time.
	page := browse(4, musicbrainz.DiscoverBrowseMaxLimit, 0)
	if len(page.Results) != 25 || page.Total != 300 || !page.HasMore || *page.NextOffset != 25 || page.Results[24].ReleaseMBID != ct.EditionID(424) {
		t.Fatalf("first editions: %+v", page)
	}
	if page = browse(4, 20, 290); len(page.Results) != 10 || page.HasMore || page.NextOffset != nil || page.Results[9].ReleaseMBID != ct.EditionID(699) {
		t.Fatalf("last editions: %+v", page)
	}
	// Every edition carries the length of the whole group's usual one.
	if page.Results[0].Group.UsualLength != 1 {
		t.Fatalf("usual length: %+v", page.Results[0].Group)
	}
	list, err := idx.GetEditionTracklist(t.Context(), uuid.MustParse(ct.EditionID(3)))
	if err != nil || list.DiscCount != 100 || list.TrackCount != 200 || list.Tracks[199].DiscPosition != 100 || list.Tracks[199].RecordingMBID != ct.RecordingID(100) || list.Group.ReleaseType != "Album" {
		t.Fatalf("box set: %+v, %v", list, err)
	}
	// A page holds the earliest editions, listed by ID. One without a disc is
	// there too, but there is nothing to open.
	if page = browse(5, 2, 0); len(page.Results) != 2 || page.Results[0].ReleaseMBID != ct.EditionID(7) || page.Results[1].ReleaseMBID != ct.EditionID(8) || page.Results[0].DiscCount != 0 {
		t.Fatalf("no discs: %+v", page)
	}
	if page = browse(6, 25, 0); page.Results == nil || len(page.Results) != 0 || page.Total != 0 {
		t.Fatalf("no editions: %+v", page)
	}

	// The type comes with a search row, and only an album has one.
	results, err := idx.Music(t.Context(), catalog.Search{Text: "harbour", Limit: 20})
	types := map[string]string{}
	for _, r := range results.Results {
		types[r.MBID] = r.ReleaseType
	}
	if want := map[string]string{ct.GroupID(1): "EP", ct.GroupID(3): "Album", ct.GroupID(4): "", ct.GroupID(5): "Single", ct.GroupID(6): "Other", song: ""}; err != nil || !maps.Equal(types, want) {
		t.Fatalf("release types: %v, %v", types, err)
	}
}

// fake answers for MusicBrainz and counts how often it was asked.
type fake struct {
	asked []string
	err   error
}

func (f *fake) BrowseReleaseGroupEditions(_ context.Context, group uuid.UUID, _, _ int) (*musicbrainz.DiscoverBrowsePage[musicbrainz.DiscoverEdition], error) {
	f.asked = append(f.asked, group.String())
	return &musicbrainz.DiscoverBrowsePage[musicbrainz.DiscoverEdition]{}, f.err
}

func (f *fake) GetEditionTracklist(_ context.Context, release uuid.UUID) (*musicbrainz.DiscoverEditionTracklist, error) {
	f.asked = append(f.asked, release.String())
	return &musicbrainz.DiscoverEditionTracklist{}, f.err
}

func TestReleaseReaderAsksMusicBrainzOnlyForWhatTheFileLacks(t *testing.T) {
	retiredGroup, retiredEdition, lost := ct.GroupID(90), ct.EditionID(90), ct.EditionID(91)
	groups := []ct.Object{ct.ReleaseGroup(1, "EP", ct.Edition(1, "2026-02-13", "XW", ct.Disc(1, "CD", ct.Track(1, 1, nil)))), ct.ReleaseGroup(2, "EP", ct.Edition(2, "2026-02-13", "XW", ct.Disc(1, "CD", ct.Track(1, 1, nil))))}
	path, idx := withTracklists(t, groups, `{"merged":["`+retiredGroup+`","`+ct.GroupID(1)+`"]}`, `{"merged":["`+retiredEdition+`","`+ct.EditionID(1)+`"]}`, `{"merged":["`+lost+`","`+ct.EditionID(99)+`"]}`)
	live := &fake{}
	var reports []error
	reader := &metadataindex.ReleaseReader{Index: idx, Live: live, Unreadable: func(err error) { reports = append(reports, err) }}
	editions := func(group string) (*musicbrainz.DiscoverBrowsePage[musicbrainz.DiscoverEdition], error) {
		return reader.BrowseReleaseGroupEditions(t.Context(), uuid.MustParse(group), 25, 0)
	}
	tracklist := func(release string) (*musicbrainz.DiscoverEditionTracklist, error) {
		return reader.GetEditionTracklist(t.Context(), uuid.MustParse(release))
	}
	asked := func(want ...string) {
		t.Helper()
		if fmt.Sprint(live.asked) != fmt.Sprint(want) {
			t.Fatalf("asked MusicBrainz for %v, want %v", live.asked, want)
		}
		live.asked = nil
	}

	for _, group := range []string{ct.GroupID(1), retiredGroup} {
		if page, err := editions(group); err != nil || len(page.Results) != 1 || page.Results[0].ReleaseGroupMBID != ct.GroupID(1) {
			t.Fatalf("%s: %+v, %v", group, page, err)
		}
	}
	for _, release := range []string{ct.EditionID(1), retiredEdition} {
		if list, err := tracklist(release); err != nil || list.ReleaseMBID != ct.EditionID(1) || list.Tracks[0].RecordingMBID != ct.RecordingID(1) {
			t.Fatalf("%s: %+v, %v", release, list, err)
		}
	}
	if _, err := reader.BrowseReleaseGroupEditions(t.Context(), uuid.MustParse(ct.GroupID(1)), 26, 0); !errors.Is(err, musicbrainz.ErrInvalidDiscoverBrowse) {
		t.Fatal("accepted an oversized page", err)
	}
	asked()

	// Newer than the file, or gone from it. The last ID shares its place in
	// the table with a real one.
	neighbor := ct.GroupID(1)[:35] + "9"
	for _, missing := range []string{ct.GroupID(7), neighbor} {
		if _, err := editions(missing); err != nil {
			t.Fatal(err)
		}
	}
	tracklist(ct.EditionID(7))
	tracklist(lost)
	asked(ct.GroupID(7), neighbor, ct.EditionID(7), lost)
	live.err = musicbrainz.ErrCatalogBusy
	if _, err := editions(ct.GroupID(7)); !errors.Is(err, musicbrainz.ErrCatalogBusy) {
		t.Fatal("hid that MusicBrainz is busy:", err)
	}
	asked(ct.GroupID(7))
	if len(reports) != 0 {
		t.Fatalf("a missing release isn't a fault: %v", reports)
	}

	// Damage is an outage for that page, never an empty album.
	damage(t, path, `UPDATE tracklist SET row=substr(row,1,20)||x'00'||substr(row,22) WHERE id=(SELECT min(id) FROM tracklist)`, `UPDATE edition_list SET row=x'0102' WHERE id=(SELECT max(id) FROM edition_list)`)
	reader.Index = open(t, path)
	if _, err := tracklist(ct.EditionID(1)); !errors.Is(err, musicbrainz.ErrCatalogBusy) {
		t.Fatal("damaged tracklist:", err)
	}
	if _, err := tracklist(ct.EditionID(2)); !errors.Is(err, musicbrainz.ErrCatalogBusy) {
		t.Fatal("tracklist of a damaged group:", err)
	}
	live.err = nil
	if _, err := editions(ct.GroupID(2)); err != nil {
		t.Fatal(err)
	}
	asked(ct.EditionID(1), ct.EditionID(2), ct.GroupID(2))
	if page, err := editions(ct.GroupID(1)); err != nil || len(page.Results) != 1 || len(reports) != 1 {
		t.Fatalf("an undamaged row: %+v, %v; reported %v", page, err, reports)
	}
	asked()

	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := reader.GetEditionTracklist(ctx, uuid.MustParse(ct.EditionID(1))); !errors.Is(err, context.Canceled) {
		t.Fatal("lost caller cancellation:", err)
	}
	asked()
	reader.Live = nil
	if _, err := editions(ct.GroupID(7)); !errors.Is(err, catalog.ErrUnavailable) {
		t.Fatal(err)
	}
}

func damage(t *testing.T, path string, statements ...string) {
	t.Helper()
	if err := os.Chmod(path, 0600); err != nil { // sealed files are read-only
		t.Fatal(err)
	}
	db, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	for _, s := range statements {
		if result, err := db.Exec(s); err != nil {
			t.Fatal(err)
		} else if n, _ := result.RowsAffected(); n == 0 && strings.HasPrefix(s, "UPDATE") {
			t.Fatalf("%s: changed nothing", s)
		}
	}
}

// A file from before tracklists, and one whose tracklists are of a later kind,
// both search as usual and leave release pages to MusicBrainz.
func TestFilesWithoutReadableTracklists(t *testing.T) {
	groups := []ct.Object{ct.ReleaseGroup(1, "EP", ct.Edition(1, "2026-02-13", "XW", ct.Disc(1, "CD", ct.Track(1, 1, nil))))}
	later, idx := withTracklists(t, groups)
	if !idx.HasTracklists() {
		t.Fatal("no tracklists")
	}
	damage(t, later, `UPDATE tracklist_manifest SET format='soundq-tracklists-v2'`)
	_, older := snapshot(t, albumRows(groups...))
	for name, idx := range map[string]*metadataindex.Index{"later": open(t, later), "older": older} {
		live := &fake{}
		reader := &metadataindex.ReleaseReader{Index: idx, Live: live}
		page, err := idx.Music(t.Context(), catalog.Search{Text: "harbour", Kind: catalog.Album, Limit: 20})
		if err != nil || len(page.Results) != 1 || page.Results[0].ReleaseType != "" || idx.HasTracklists() || idx.Info().TracklistsSHA256 != "" {
			t.Fatalf("%s: %+v, %v; %+v", name, page, err, idx.Info())
		}
		if _, err := reader.BrowseReleaseGroupEditions(t.Context(), uuid.MustParse(ct.GroupID(1)), 25, 0); err != nil || len(live.asked) != 1 {
			t.Fatalf("%s: %v, asked %v", name, err, live.asked)
		}
		if _, err := idx.GetEditionTracklist(t.Context(), uuid.MustParse(ct.EditionID(1))); !errors.Is(err, catalog.ErrNotFound) {
			t.Fatalf("%s: %v", name, err)
		}
	}
}

func TestTracklistsMustBelongToTheSnapshot(t *testing.T) {
	groups := []ct.Object{ct.ReleaseGroup(1, "EP", ct.Edition(1, "2026-02-13", "XW", ct.Disc(1, "CD", ct.Track(1, 1, nil), ct.Track(2, 2, nil))))}
	rows := ct.Exported(groups[0])
	good := ct.Tracklists(8, rows...)
	for name, tracklists := range map[string][]byte{
		"another time":      ct.Tracklists(9, rows...),
		"a catalog":         ct.Feed(0, 8, albumRows(groups...)...),
		"cut short":         good[:len(good)-2],
		"changed":           bytes.Replace(good, []byte("Song 2"), []byte("Song 3"), 1),
		"no editions":       ct.Tracklists(8),
		"a group twice":     ct.Tracklists(8, append(rows, rows...)...),
		"a missing track":   ct.Tracklists(8, rows[0], strings.Replace(rows[1], `"position":2`, `"position":3`, 1)),
		"no group":          ct.Tracklists(8, rows[1]),
		"another group":     ct.Tracklists(8, append(rows, ct.Exported(ct.ReleaseGroup(2, "EP"))...)...),
		"an unknown row":    ct.Tracklists(8, append(rows, `{"label":{}}`)...),
		"an ID out of line": ct.Tracklists(8, rows[0], strings.Replace(rows[1], `{"id":`, `{"x":1,"id":`, 1)),
	} {
		out := filepath.Join(t.TempDir(), "new.sqlite")
		if _, err := metadataindex.BuildWithTracklists(t.Context(), out, bytes.NewReader(ct.Feed(0, 8, albumRows(groups...)...)), bytes.NewReader(tracklists)); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}
