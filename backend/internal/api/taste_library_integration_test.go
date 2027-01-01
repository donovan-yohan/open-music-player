package api

import (
	"fmt"
	"slices"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/taste"
)

func TestTasteSavedLibrarySeedsPicksWithoutHistory(t *testing.T) {
	f, provider := onlineFixture(t)
	seed := newRadioSeed(t, f.db, t.Context())
	artist := uuid.NewString()
	known, next := catalogSong(artist, "Saved"), catalogSong(artist, "More")
	next.ReleaseDate = "2001-01-01"
	f.importRows(0, 1, known, next)
	id := seed(f.account, known.Title, "Original credit", "owned/saved", 180000, 0)
	f.mustExec(`INSERT INTO track_metadata_overrides(user_id,track_id,artist) VALUES($1,$2,$3),($4,$2,'Foreign credit')`, f.account, id, known.Artist, f.other)
	blocked, down := uuid.NewString(), uuid.NewString()
	blockedID := seed(f.account, "Blocked", "Muted", "owned/blocked", 180000, 0)
	downID := seed(f.account, "Down", "Rejected", "owned/down", 180000, 0)
	f.mustExec(`UPDATE tracks SET mb_artist_id=$1 WHERE id=$2`, blocked, blockedID)
	f.mustExec(`UPDATE tracks SET mb_recording_id=$1 WHERE id=$2`, down, downID)
	f.mustExec(`INSERT INTO weekly_profiles(user_id,state) VALUES($1,$2)`, f.account, `{"Feedback":{"`+down+`":{"vote":"down"}},"Artists":{"`+blocked+`":{"blocked":true}}}`)
	seed(f.other, "Foreign", "Other", "other/song", 180000, 0)
	seed(f.account, "Missing", "No audio", " ", 180000, 0)
	seed(f.account, "Invalid", "Unknown Artist", "owned/invalid", 180000, 0)
	p, err := f.repo.ListeningTaste(t.Context(), f.account)
	if err != nil || p.Revision != taste.NoRevision || len(p.Songs) != 1 || !p.Index().Known(known.Artist, known.Title) {
		t.Fatalf("saved Library song missing or leaked evidence: %+v %v", p, err)
	}
	if page := picksOf(t, f, f.account); len(page.Songs) != 1 || page.Songs[0].MBID != next.MBID || page.Songs[0].SourceID != "" || page.Songs[0].CanSave {
		t.Fatalf("wanted related metadata only: %+v", page)
	}
	if summary := importsOf(t, f, f.account, nil); summary.SongCount != 0 || summary.CanMatch || len(provider.matches)+provider.feeds != 0 {
		t.Fatal(summary)
	}
	f.mustExec(`DELETE FROM user_library WHERE user_id=$1 AND track_id=$2`, f.account, id)
	if page := picksOf(t, f, f.account); page.Status != "no_profile" {
		t.Fatal(page)
	}
	for _, table := range []string{"play_events", "track_favorites", "taste_profiles", "download_jobs"} {
		f.count(table, 0)
	}
}

func TestTasteSavedLibraryBoundAndEngagement(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	seed := newRadioSeed(t, f.db, t.Context())
	old := seed(f.account, "Outside", "Old", "owned/old", 180000, 0)
	played := seed(f.account, "Played", "Other", "owned/played", 180000, 0)
	f.mustExec(`INSERT INTO play_events(user_id,track_id) VALUES($1,$2)`, f.account, played)
	f.mustExec(`WITH added AS (
		INSERT INTO tracks(identity_hash,title,artist,storage_key,duration_ms)
		SELECT 'taste-'||i,'Song '||i,'Group','owned/song',180000 FROM generate_series(1,512) AS i RETURNING id)
		INSERT INTO user_library(user_id,track_id) SELECT $1,id FROM added`, f.account)
	p, err := f.repo.ListeningTaste(t.Context(), f.account)
	if err != nil || len(p.Songs) != 513 || p.Index().Known("Old", "Outside") || !p.Index().Known("Other", "Played") {
		t.Fatalf("saved window displaced independent listening: %d, %v", len(p.Songs), err)
	}
	// Re-saving an older ID uses membership time, not track creation order.
	f.mustExec(`DELETE FROM user_library WHERE user_id=$1 AND track_id=$2`, f.account, old)
	f.mustExec(`INSERT INTO user_library(user_id,track_id) VALUES($1,$2)`, f.account, old)
	p, err = f.repo.ListeningTaste(t.Context(), f.account)
	if err != nil || len(p.Songs) != 513 || !p.Index().Known("Old", "Outside") {
		t.Fatalf("missed re-added membership: %d, %v", len(p.Songs), err)
	}
}

func TestTasteSavedLibrarySurvivesFullImportSeedWindow(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	known := catalogSong(uuid.NewString(), "Saved")
	next := catalogSong(known.ArtistMBIDs[0], "Follow-up")
	next.ReleaseDate = "2001-01-01"
	other := catalogSong(uuid.NewString(), "Imported")
	other.Artist = "Another artist"
	extra := catalogSong(other.ArtistMBIDs[0], "Supplement")
	extra.Artist, extra.ReleaseDate = other.Artist, next.ReleaseDate
	f.importRows(0, 1, known, next, other, extra)
	newRadioSeed(t, f.db, t.Context())(f.account, known.Title, known.Artist, "owned/saved", 180000, 0)
	imports := []taste.Song{{Artist: other.Artist, Title: other.Title, Weight: 100}}
	for i := range 128 {
		imports = append(imports, taste.Song{Artist: fmt.Sprintf("Imported %d", i), Title: "Top", Weight: 99})
	}
	summary := importsOf(t, f, f.account, replaceImport("none", "spotify", imports...))
	page := picksOf(t, f, f.account)
	var got []string
	for _, row := range page.Songs {
		got = append(got, row.MBID)
	}
	if page.Revision != summary.Revision || len(got) != 2 || !slices.Contains(got, next.MBID) || !slices.Contains(got, extra.MBID) {
		t.Fatalf("expected Library and imported artists: %+v", page)
	}
}

func TestTasteSavedLibraryContextAndMix(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	seed := newRadioSeed(t, f.db, t.Context())
	add := func(title, artist string, bpm float64) int64 {
		return seed(f.account, title, artist, "owned/"+title, 180000, bpm)
	}
	playlist := f.playlist(add("Anchor", "Context", 120))
	plain := add("Unrelated", "Solo", 120)
	var omit, fallback []int64
	for _, artist := range []string{"North", "South", "West", "East"} {
		omit = append(omit, add("Saved "+artist, artist, 80))
		fallback = append(fallback, add("Another "+artist, artist, 120))
	}
	match := add("Related", "Context", 120)
	read := contextRadio(t, f, radioPresentAudio{})
	for _, mode := range []string{"playlist", "mix"} {
		get := func(variation, offset int) []int64 {
			body := fmt.Sprintf(`{"context":"playlist","playlistId":%d,"mode":%q,"sources":"library","variation":%d,"limit":10,"offset":%d,"excludeTrackIds":[%d,%d,%d]}`, playlist, mode, variation, offset, omit[0], omit[1], omit[2])
			var ids []int64
			for _, row := range read(f.account, body) {
				ids = append(ids, row.Track.ID)
			}
			return ids
		}
		first := get(1, 0)
		if len(first) < 6 || first[0] != match || slices.Contains(first[:5], plain) || (mode == "mix" && slices.Contains(first, omit[3])) {
			t.Fatalf("%s: expected context then four distinct saved artists, got %v", mode, first)
		}
		for _, id := range omit[:3] {
			if slices.Contains(first, id) {
				t.Fatalf("%s: excluded save returned: %v", mode, first)
			}
		}
		if !slices.Equal(get(1, 1), first[1:]) || !slices.Equal(get(1, 0), first) {
			t.Fatalf("%s: unstable continuation", mode)
		}
		for _, id := range fallback[:3] {
			if !slices.Contains(first[1:5], id) {
				t.Fatalf("%s: artist missing: %v", mode, first)
			}
		}
		if other := get(2, 0); len(other) != len(first) || other[0] != match || slices.Equal(first[:5], other[:5]) {
			t.Fatalf("%s: no within-tier variety: %v", mode, other)
		}
	}
}
