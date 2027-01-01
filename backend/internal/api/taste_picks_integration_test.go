package api

import (
	"encoding/json"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
)

const picksPath = "me/discovery/picks"

type personalPage struct {
	Revision, Source, Status string
	IndexAsOf                *time.Time
	IndexRefs                map[string]string
	Songs, Releases          []catalog.Entry
}

func picksOf(t *testing.T, f *catalogFixture, user uuid.UUID) personalPage {
	t.Helper()
	var p personalPage
	if err := json.Unmarshal(tasteRequest(t, f, user, picksPath, nil, 200), &p); err != nil {
		t.Fatal(err)
	}
	if p.Revision == "" || p.Songs == nil || p.Releases == nil || p.Status == "" {
		t.Fatalf("invalid picks: %+v", p)
	}
	return p
}

func TestTastePicksFromColdStartToPlaylist(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	user := f.account
	seed := catalogSong(uuid.NewString(), "Paper")
	artist := seed.ArtistMBIDs[0]
	fresh := catalogSong(artist, "Storm")
	fresh.ReleaseDate = time.Now().UTC().AddDate(0, 0, -3).Format(time.DateOnly)
	old := catalogSong(artist, "House")
	old.ReleaseDate = "2001-01-01"
	related := catalogSong(uuid.NewString(), "Light")
	related.Artist = "Red Balloon"
	seed.RelatedMBIDs = []string{related.MBID}
	future := catalogSong(artist, "Tomorrow")
	future.ReleaseDate = time.Now().UTC().AddDate(0, 0, 2).Format(time.DateOnly)
	owned := catalogSong(artist, "Home")
	muted := catalogSong(artist, "Mute")
	blocked := catalogSong(uuid.NewString(), "Blocked")
	blocked.Artist = "No thanks"
	seed.RelatedMBIDs = append(seed.RelatedMBIDs, blocked.MBID)
	unrelated := catalogSong(uuid.NewString(), "Not relevant")
	unrelated.Artist = "Other"
	unrelated.Weight = 999
	f.importRows(0, 1, seed, old, related, fresh, future, owned, muted, blocked, unrelated)
	if p := picksOf(t, f, user); p.Status != "no_profile" || len(p.Songs)+len(p.Releases) != 0 {
		t.Fatal(p)
	}
	p := profileOf(t, f, user, `{"revision":"none","songs":[{"artist":"fixture artist","title":"Paper","weight":98}]}`)
	f.owned(owned)
	f.mustExec(`INSERT INTO weekly_profiles(user_id,state) VALUES($1,$2)`, user, `{"Feedback":{"`+muted.MBID+`":{"vote":"down"}},"Artists":{"`+blocked.ArtistMBIDs[0]+`":{"blocked":true}}}`)
	grant := f.grant(related, true)
	if other := picksOf(t, f, f.other); other.Status != "no_profile" || len(other.Songs)+len(other.Releases) != 0 {
		t.Fatalf("other: %+v", other)
	}
	page := picksOf(t, f, user)
	if page.Source != "catalog" || page.Status != "ready" || page.Revision != p.Revision || len(page.Songs) != 2 || len(page.Releases) != 1 || page.Releases[0].MBID != fresh.MBID || page.Releases[0].CanSave || page.Releases[0].SourceID != "" || page.Songs[0].MBID != related.MBID || page.Songs[1].MBID != old.MBID || page.Songs[0].SourceID != grant.SourceID || !page.Songs[0].CanSave || page.Songs[0].Reason == "" {
		t.Fatalf("personalized results: %+v", page)
	}
	playlist := f.playlist()
	var offers catalog.Page
	f.request(user, "recommendations", catalog.Recommendation{Mode: "playlist", PlaylistID: playlist}, 200, &offers)
	if len(offers.Results) != 2 || offers.Results[0].MBID != related.MBID || !offers.Results[0].CanSave || offers.Results[1].TrackID <= 0 {
		t.Fatalf("empty playlist: %+v", offers)
	}
	f.request(f.other, "recommendations", catalog.Recommendation{Mode: "playlist", PlaylistID: playlist}, 404, nil)
	f.count("playlist_tracks WHERE playlist_id=$1", 0, playlist)
	f.count("user_library WHERE user_id=$1", 1, user)
	var receipt catalog.Receipt
	f.request(user, "recordings/"+related.MBID+"/save", catalog.Save{SourceID: grant.SourceID, PlaylistID: playlist}, 200, &receipt)
	if !receipt.Added || !receipt.Saved || receipt.PlaylistID != playlist || receipt.MBID != related.MBID {
		t.Fatal(receipt)
	}
	if updated := picksOf(t, f, user); len(updated.Songs) != 1 || updated.Songs[0].MBID != old.MBID {
		t.Fatalf("offered saved recording: %+v", updated)
	}
	profileOf(t, f, user, map[string]any{"revision": p.Revision, "remove": true})
	// The saved recording still contributes after withdrawing the import,
	// but cannot revive the imported seed's recommendations.
	if cleared := picksOf(t, f, user); cleared.Status != "empty" || len(cleared.Releases)+len(cleared.Songs) != 0 {
		t.Fatal(cleared)
	}
	f.count("playlist_tracks WHERE playlist_id=$1 AND track_id=$2", 1, playlist, receipt.TrackID)
	f.count("user_library WHERE user_id=$1", 2, user)
	f.count("play_events WHERE user_id=$1", 0, user)
	f.count("download_jobs", 0)
}

func TestTasteCannotExpandBlockedSeeds(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	seed := catalogSong(uuid.NewString(), "Paper")
	other := catalogSong(uuid.NewString(), "Night")
	other.Artist = "Other Artist"
	seed.RelatedMBIDs = []string{other.MBID}
	f.importRows(0, 1, seed, other)
	f.grant(other, true)
	profileOf(t, f, f.account, `{"revision":"none","songs":[{"artist":"Fixture Artist","title":"Paper","weight":65}]}`)
	playlist := f.playlist()
	check := func(count int) {
		t.Helper()
		p := picksOf(t, f, f.account)
		var offers catalog.Page
		f.request(f.account, "recommendations", catalog.Recommendation{Mode: "playlist", PlaylistID: playlist}, 200, &offers)
		if len(p.Songs) != count || len(offers.Results) != count {
			t.Fatalf("want %d offers; picks=%+v, playlist=%+v", count, p.Songs, offers.Results)
		}
	}
	check(1)
	f.mustExec(`INSERT INTO weekly_profiles(user_id,state) VALUES($1,$2)`, f.account, `{"Artists":{"`+seed.ArtistMBIDs[0]+`":{"blocked":true}}}`)
	check(0)
	f.mustExec(`UPDATE weekly_profiles SET state=$2 WHERE user_id=$1`, f.account, `{"Feedback":{"`+seed.MBID+`":{"vote":"down"}}}`)
	check(0)
}

func TestTastePicksNormalizeArtistCreditsBeforeSeedLookup(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	artist := uuid.NewString()
	seed, pick := catalogSong(artist, "Paper"), catalogSong(artist, "Storm")
	seed.Artist, pick.Artist = "Cafe\u0301\u00a0Piers", "Café Piers"
	f.importRows(0, 1, seed, pick)
	profileOf(t, f, f.account, `{"revision":"none","songs":[{"artist":"Café  Piers","title":"Paper","weight":65}]}`)
	if p := picksOf(t, f, f.account); len(p.Songs) != 1 || p.Songs[0].MBID != pick.MBID {
		t.Fatalf("lost the artist on whitespace or Unicode normalization: %+v", p)
	}
}

func TestTastePicksResolveCreditCaseBeforeChoosingAnArtist(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	seed := catalogSong(uuid.NewString(), "Mirror")
	other := catalogSong(uuid.NewString(), "Mirror")
	seed.Artist, other.Artist = "élan", "Élan"
	pick := catalogSong(seed.ArtistMBIDs[0], "Storm")
	pick.Artist = seed.Artist
	// This credit shares search terms, not the imported artist's exact key.
	unaccented := catalogSong(uuid.NewString(), "Mirror")
	unaccented.Artist = "Elan"
	rows := []catalog.Record{seed, pick, unaccented}
	for range 10 {
		unrelated := catalogSong(uuid.NewString(), "Mirror")
		unrelated.Weight = 100
		rows = append(rows, unrelated)
	}
	f.importRows(0, 1, rows...)
	profileOf(t, f, f.account, `{"revision":"none","songs":[{"artist":"Élan","title":"Mirror","weight":65}]}`)
	if p := picksOf(t, f, f.account); len(p.Songs) != 1 || p.Songs[0].MBID != pick.MBID {
		t.Fatalf("lost a unique credit among unrelated artists: %+v", p)
	}
	f.importRows(1, 2, other)
	if p := picksOf(t, f, f.account); p.Status != "empty" || len(p.Songs)+len(p.Releases) != 0 {
		t.Fatalf("picked a namesake after a case-only credit change: %+v", p)
	}
}

func TestTastePicksRefuseTruncatedFoldedTitleMatches(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	artist := uuid.NewString()
	rows := []catalog.Record{catalogSong(artist, "Another song"), catalogSong(uuid.NewString(), "Mirror")}
	for i := range 9 {
		song := catalogSong(artist, "Mirror")
		if i == 0 {
			song.Title = "Mirror!"
		}
		song.Weight = 100
		rows = append(rows, song)
	}
	f.importRows(0, 1, rows...)
	profileOf(t, f, f.account, `{"revision":"none","songs":[{"artist":"Fixture Artist","title":"Mirror","weight":65}]}`)
	if p := picksOf(t, f, f.account); p.Status != "empty" || len(p.Songs)+len(p.Releases) != 0 {
		t.Fatalf("chose an artist without seeing all candidates: %+v", p)
	}
}

func TestTastePicksRejectAmbiguousArtistAndUnrelatedFallback(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	a, b := catalogSong(uuid.NewString(), "Mirror"), catalogSong(uuid.NewString(), "Mirror")
	f.importRows(0, 1, a, b, catalogSong(a.ArtistMBIDs[0], "Wrong artist?"))
	profileOf(t, f, f.account, `{"revision":"none","songs":[{"artist":"Fixture Artist","title":"Mirror","weight":65}]}`)
	if p := picksOf(t, f, f.account); p.Source != "catalog" || p.Status != "empty" || len(p.Songs)+len(p.Releases) != 0 {
		t.Fatal(p)
	}
	tasteRequest(t, f, f.account, picksPath+"?userId=foreign", nil, 400)
}
