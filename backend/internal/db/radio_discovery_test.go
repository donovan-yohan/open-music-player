package db

import (
	"bytes"
	"fmt"
	"path/filepath"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/radio"
	"github.com/openmusicplayer/backend/internal/taste"
)

func discoveryIndex(t *testing.T, rows []catalog.Record) *metadataindex.Index {
	t.Helper()
	path := filepath.Join(t.TempDir(), "music.sqlite")
	if _, err := metadataindex.Build(t.Context(), path, bytes.NewReader(catalogtest.Feed(0, 8, rows...))); err != nil {
		t.Fatal(err)
	}
	idx, err := metadataindex.Open(t.Context(), path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { idx.Close() })
	return idx
}

func TestRadioDiscoveryArtists(t *testing.T) {
	a, b, c := uuid.New(), uuid.New(), uuid.New()
	var rows []catalog.Record
	for _, artist := range []catalog.Identity{{MBID: a.String(), Title: "Twin"}, {MBID: b.String(), Title: "Twin"}, {MBID: c.String(), Title: "Sól"}} {
		artist.Kind = catalog.Artist
		rows = append(rows, catalog.Record{Identity: artist}, catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: uuid.NewString(), Title: "Song", Artist: artist.Title, ArtistMBIDs: []string{artist.MBID}, DurationMS: 600000, Album: "Album"}})
	}
	idx := discoveryIndex(t, rows)
	w := radioWindow{}
	for _, name := range []string{"Twin", "Sol", "Sól Trio"} {
		got, err := w.discoveryPostings(t.Context(), idx, []radio.Features{{Artist: name}})
		if err != nil || len(got) != 0 {
			t.Fatalf("ambiguous or inexact credit %s: %v %v", name, got, err)
		}
	}
	w.profile = taste.Profile{Songs: []taste.Song{{Artist: "SÓL", Title: "Other", Weight: 10}}}.Index()
	got, err := w.discoveryPostings(t.Context(), idx, []radio.Features{{VerifiedArtistID: b, Artist: "Twin"}})
	if err != nil || len(got) != 2 || got[0].MBID != rows[3].MBID || got[1].MBID != rows[5].MBID || got[1].DurationMS != 600000 || got[1].Album != "Album" {
		t.Fatal(got, err)
	}
}

func TestRadioDiscoveryLibraryBeforeCutoff(t *testing.T) {
	var rows []catalog.Record
	var imports []taste.Song
	for i := range 16 {
		name, id := fmt.Sprintf("Group %02d", i), uuid.NewString()
		rows = append(rows, catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, MBID: id, Title: name}})
		for j := range 32 {
			rows = append(rows, catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: uuid.NewString(), Title: fmt.Sprintf("Follow %02d", j), Artist: name, ArtistMBIDs: []string{id}, DurationMS: 120000}})
		}
		if i > 1 {
			imports = append(imports, taste.Song{Artist: name, Title: "Known", Weight: 100})
		}
	}
	idx := discoveryIndex(t, rows)
	p := taste.Profile{Songs: imports}.WithListening(nil, []taste.Song{{Artist: "Group 01", Title: "Saved", Weight: 1}})
	w := radioWindow{profile: p.Index()}
	got, err := w.discoveryPostings(t.Context(), idx, []radio.Features{{Artist: "Group 00"}})
	if err != nil || len(got) != 512 {
		t.Fatalf("full discovery pool: %d, %v", len(got), err)
	}
	for i, rec := range got[:64] {
		if rec.Artist != fmt.Sprintf("Group %02d", i/32) {
			t.Fatalf("position %d: %s before context and Library batches finished", i, rec.Artist)
		}
	}
}

func TestRadioDiscoveryWindow(t *testing.T) {
	a, b := uuid.NewString(), uuid.NewString()
	rows := []catalog.Record{{Identity: catalog.Identity{Kind: catalog.Artist, MBID: a, Title: "Sun"}}, {Identity: catalog.Identity{Kind: catalog.Artist, MBID: b, Title: "Moon"}}}
	for i := range 80 {
		rows = append(rows, catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: uuid.NewString(), Title: fmt.Sprintf("Song %d", i), Artist: "Sun", ArtistMBIDs: []string{a}, DurationMS: 123456}})
	}
	rows[2].Artist = "Wrong"
	rows[3].ArtistMBIDs = []string{a, b}
	rows[4].DurationMS = 600001
	rows[5].DurationMS = 0
	rows[6].ReleaseDate = "2099-01-01"
	rows[7].Artist = "Moon"
	rows[7].ArtistMBIDs = []string{b}
	idx := discoveryIndex(t, rows)
	get := func(offset int, variation int32) []catalog.Record {
		t.Helper()
		req, err := radio.NewContextRequest(nil, nil, 5, radio.Playlist, radio.Context{Kind: "song", Sources: "all", SeedMBID: rows[8].MBID, ExcludeMBIDs: []string{rows[9].MBID}, Offset: offset, Variation: variation})
		if err != nil {
			t.Fatal(err)
		}
		w := radioWindow{request: req, excluded: []string{rows[10].MBID}, blocked: []string{b}}
		got, err := w.discoveryPostings(t.Context(), idx, []radio.Features{{Artist: "Moon"}, {Artist: "Sun"}, {Artist: "Sun"}})
		if err != nil || len(got) != 32 {
			t.Fatalf("got %d songs, %v", len(got), err)
		}
		return got
	}
	first, next, refresh := get(0, 0), get(5, 0), get(0, 1)
	for i, item := range first {
		if item.MBID != rows[11+i].MBID || item.MBID != next[i].MBID || refresh[i].MBID != rows[12+i].MBID {
			t.Fatalf("unexpected row %d: %s, %s, %s", i, item.Title, next[i].Title, refresh[i].Title)
		}
	}
}
