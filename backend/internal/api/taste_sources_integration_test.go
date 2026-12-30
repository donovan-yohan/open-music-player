package api

import (
	"encoding/json"
	"fmt"
	"net/http/httptest"
	"reflect"
	"slices"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/taste"
)

const importsPath = tastePath + "/imports"

type importReceipt struct {
	taste.Summary
	Imports map[string]struct {
		SongCount, ArtistCount int
		Samples                []taste.Song
	}
}

func importsOf(t *testing.T, f *catalogFixture, user uuid.UUID, body any) importReceipt {
	t.Helper()
	var p importReceipt
	if err := json.Unmarshal(tasteRequest(t, f, user, importsPath, body, 200), &p); err != nil {
		t.Fatal(err)
	}
	if p.Revision == "" || p.Samples == nil || len(p.Imports) != 2 || p.Imports["youtube"].Samples == nil || p.Imports["spotify"].Samples == nil {
		t.Fatalf("incomplete import receipt: %+v", p)
	}
	return p
}

func replaceImport(revision, source string, songs ...taste.Song) map[string]any {
	return map[string]any{"revision": revision, "source": source, "songs": songs}
}

func removeImport(revision, source string) map[string]any {
	return map[string]any{"revision": revision, "source": source, "remove": true}
}

func TestTasteSourcesPreserveEachOther(t *testing.T) {
	f, provider := onlineFixture(t)
	user := f.account
	original := taste.Song{Artist: "Café", Title: "Low Tide", Weight: 60}
	live := taste.Song{Artist: "Café", Title: "Low Tide (Live)", Weight: 24}
	shared := taste.Song{Artist: "CAFE\u0301", Title: "LOW  TIDE", Weight: 76}
	other := taste.Song{Artist: "Wave", Title: "Here", Weight: 68}
	legacy := profileOf(t, f, user, map[string]any{"revision": "none", "songs": []taste.Song{original, live}})
	before := importsOf(t, f, user, nil)
	if before.Revision != legacy.Revision || before.Imports["youtube"].SongCount != 2 || before.Imports["spotify"].SongCount != 0 {
		t.Fatal("existing import lost", before)
	}
	p := importsOf(t, f, user, replaceImport(before.Revision, "spotify", other, shared))
	if p.SongCount != 3 || p.ArtistCount != 2 || p.Imports["spotify"].SongCount != 2 || !reflect.DeepEqual(p.Imports["youtube"], before.Imports["youtube"]) || p.Revision == before.Revision || !p.CanMatch {
		t.Fatal("wrong union", p)
	}
	actual, err := f.repo.Taste(t.Context(), user)
	if err != nil || !slices.Equal(actual.Songs, []taste.Song{shared, other, live}) || actual.Index().Artists[0].Strength != 82 {
		t.Fatal("overlap was counted twice or a version was lost", actual.Songs, err)
	}
	if again := importsOf(t, f, user, replaceImport(p.Revision, "spotify", shared, other)); !reflect.DeepEqual(again, p) {
		t.Fatal("repeat changed profile", again)
	}
	if err := f.db.Migrate(); err != nil {
		t.Fatal(err)
	}
	tasteRequest(t, f, user, importsPath, removeImport(before.Revision, "youtube"), 409)
	tasteRequest(t, f, f.other, importsPath, removeImport(p.Revision, "spotify"), 409)
	tasteRequest(t, f, user, tastePath, nil, 409)
	tasteRequest(t, f, user, tastePath, map[string]any{"revision": p.Revision, "remove": true}, 409)
	tasteRequest(t, f, user, tastePath, map[string]any{"revision": p.Revision, "songs": []taste.Song{live}}, 409)
	tasteRequest(t, f, user, tastePath+"/match", map[string]any{"revision": p.Revision, "enabled": true}, 409)
	if !reflect.DeepEqual(importsOf(t, f, user, nil), p) || importsOf(t, f, f.other, nil).SongCount != 0 || len(provider.matches)+provider.feeds != 0 {
		t.Fatal("rejected request escaped the account or consent boundary")
	}
	onlyYouTube := importsOf(t, f, user, removeImport(p.Revision, "spotify"))
	if onlyYouTube.SongCount != 2 || onlyYouTube.Samples[0] != original || profileOf(t, f, user, nil).Songs != 2 {
		t.Fatal("removing Spotify should restore YouTube's weight", onlyYouTube)
	}
	both := importsOf(t, f, user, replaceImport(onlyYouTube.Revision, "spotify", other))
	onlySpotify := importsOf(t, f, user, removeImport(both.Revision, "youtube"))
	if ok, err := f.repo.CurrentTaste(t.Context(), user, onlySpotify.Revision); err != nil || !ok || !slices.Equal(onlySpotify.Samples, []taste.Song{other}) {
		t.Fatal("Spotify-only profile not current", ok, err, onlySpotify)
	}
	removed := importsOf(t, f, user, removeImport(onlySpotify.Revision, "spotify"))
	if removed.SongCount != 0 || removed.Revision == "none" || picksOf(t, f, user).Status != "no_profile" {
		t.Fatal("final removal did not leave an empty revision", removed)
	}
	tasteRequest(t, f, user, importsPath, replaceImport("none", "youtube", original), 409)
	for _, table := range []string{"user_library", "play_events", "track_favorites", "playlists", "weekly_profiles", "download_jobs", "release_radar_daily"} {
		f.count(table+" WHERE user_id=$1", 0, user)
	}
}

func TestTasteSourcesRequireOneReviewedSource(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	for _, route := range []struct{ method, path string }{
		{"GET", importsPath}, {"POST", importsPath}, {"POST", importsPath + "/match"},
	} {
		w := httptest.NewRecorder()
		f.router.ServeHTTP(w, httptest.NewRequest(route.method, "/api/v1/"+route.path, nil))
		if w.Code != 401 || w.Header().Get("Cache-Control") != "private, no-store" {
			t.Fatal(route, w.Code, w.Header())
		}
	}
	for _, raw := range []string{
		`{"revision":"none","remove":true}`,
		`{"revision":"none","source":null,"remove":true}`,
		`{"revision":"none","source":"Spotify","remove":true}`,
		`{"revision":"none","source":"spotify","source":"youtube","remove":true}`,
		`{"revision":"none","source":"spotify","remove":true,"songs":[]}`,
		`{"revision":"none","source":"spotify","songs":[]}`,
		`{"revision":"none","source":"spotify","songs":[{"artist":"Wave","title":"Here","weight":68,"ts":"private"}]}`,
		`{"revision":"none","source":"spotify","songs":[{"artist":"Wave","title":"spotify:track:0123456789012345678901","weight":68}]}`,
	} {
		tasteRequest(t, f, f.account, importsPath, raw, 400)
	}
	tasteRequest(t, f, f.account, tastePath, removeImport("none", "spotify"), 400)
	f.count(`taste_profiles WHERE user_id=$1`, 0, f.account)
	// One of these names must not sink the rest of someone's import.
	names := []taste.Song{
		{Artist: "will.i.am", Title: "Spotify: Live Session", Weight: 68}, {Artist: "re:member", Title: "NieR:Automata", Weight: 60},
	}
	profileOf(t, f, f.other, map[string]any{"revision": "none", "songs": names})
	if p := importsOf(t, f, f.account, replaceImport("none", "spotify", names...)); p.SongCount != len(names) {
		t.Fatal("dropped an ordinary name", p)
	}
}

func TestTasteSourcesConcurrentAndFull(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	start, status := make(chan struct{}), make(chan int, 2)
	for _, source := range []string{"youtube", "spotify"} {
		go func() {
			<-start
			status <- f.send(f.account, importsPath, replaceImport("none", source, taste.Song{Artist: "Wave", Title: source, Weight: 32})).Code
		}()
	}
	close(start)
	a, b := <-status, <-status
	if min(a, b) != 200 || max(a, b) != 409 {
		t.Fatalf("competing source edits: %d %d", a, b)
	}
	p := importsOf(t, f, f.account, nil)
	for _, source := range []string{"spotify", "youtube"} {
		songs := make([]taste.Song, 2048)
		for i := range songs {
			songs[i] = taste.Song{Artist: fmt.Sprintf("%s %04d", source, i), Title: "First", Weight: 72}
		}
		p = importsOf(t, f, f.account, replaceImport(p.Revision, source, songs...))
	}
	if p.SongCount != 4096 || p.ArtistCount != 4096 || !reflect.DeepEqual(p, importsOf(t, f, f.account, nil)) {
		t.Fatal("a full second import displaced the first", p)
	}
}

func TestTasteSourcesPersonalizeTheSameShelf(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	first := catalogSong(uuid.NewString(), "North")
	second := catalogSong(uuid.NewString(), "South")
	second.Artist = "Other Coast"
	firstSeed := catalogSong(first.ArtistMBIDs[0], "Seed")
	secondSeed := catalogSong(second.ArtistMBIDs[0], "Seed")
	secondSeed.Artist = second.Artist
	f.importRows(0, 1, firstSeed, secondSeed, first, second)
	p := importsOf(t, f, f.account, replaceImport("none", "spotify", taste.Song{Artist: second.Artist, Title: "Seed", Weight: 84}))
	if page := picksOf(t, f, f.account); len(page.Songs) != 1 || page.Songs[0].MBID != second.MBID {
		t.Fatal("unexpected single-source picks", page)
	}
	p = importsOf(t, f, f.account, replaceImport(p.Revision, "youtube", taste.Song{Artist: first.Artist, Title: "Seed", Weight: 64}))
	page := picksOf(t, f, f.account)
	if page.Revision != p.Revision || len(page.Songs) != 2 || page.Songs[0].MBID != second.MBID || page.Songs[1].MBID != first.MBID || page.Songs[0].CanSave || page.Songs[1].CanSave {
		t.Fatal("missing combined cold-start picks or unexpected grant", page)
	}
	importsOf(t, f, f.account, removeImport(p.Revision, "spotify"))
	if page := picksOf(t, f, f.account); len(page.Songs) != 1 || page.Songs[0].MBID != first.MBID || picksOf(t, f, f.other).Status != "no_profile" {
		t.Fatal("stale or foreign recommendation", page)
	}
}

// Without a publication, picks come from the local index. Every import must
// lead to the exact recording there, including when it is the only one saved.
func TestTasteSourcesOpenExactRecordings(t *testing.T) {
	artist := func(name string) catalog.Record {
		return catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, Title: name, MBID: uuid.NewString()}}
	}
	north, south := artist("Fixture Artist"), artist("Other Coast")
	first, second := catalogSong(north.MBID, "North"), catalogSong(south.MBID, "South")
	second.Artist = south.Title
	first.ReleaseDate, second.ReleaseDate = "2016-01-01", "2016-01-01"
	f := newCatalogFixture(t, CatalogOptions{MetadataIndex: sourceIndex(t, north, south, first, second)})
	opens := func(revision string, want ...catalog.Record) {
		t.Helper()
		page := picksOf(t, f, f.account)
		if page.Source != "index" || page.Revision != revision || len(page.Songs) != len(want) || len(page.IndexRefs) != len(want) {
			t.Fatal("wrong picks for the saved imports", page)
		}
		for i, record := range want {
			ref := page.IndexRefs[record.MBID]
			if page.Songs[i].MBID != record.MBID || ref == "" {
				t.Fatal("a suggestion has no exact recording", page)
			}
			f.request(f.account, "recordings/"+record.MBID+"/sources?indexRef="+ref, nil, 200, nil)
		}
	}
	p := importsOf(t, f, f.account, replaceImport("none", "spotify", taste.Song{Artist: second.Artist, Title: "Seed", Weight: 84}))
	opens(p.Revision, second)
	p = importsOf(t, f, f.account, replaceImport(p.Revision, "youtube", taste.Song{Artist: first.Artist, Title: "Seed", Weight: 64}))
	opens(p.Revision, second, first)
	p = importsOf(t, f, f.account, removeImport(p.Revision, "spotify"))
	opens(p.Revision, first)
	f.count("user_library", 0)
	f.count("download_jobs", 0)
}
