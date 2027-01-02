package api

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/url"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
)

// fakeLive stands in for MusicBrainz and records what it was asked.
type fakeLive struct {
	rows  map[string][]catalog.Record
	fail  map[string]error
	calls []string
}

func (l *fakeLive) search(ctx context.Context, kind, text, artist string) ([]catalog.Record, error) {
	l.calls = append(l.calls, kind)
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	return l.rows[kind], l.fail[kind]
}

func (f *catalogFixture) music(user uuid.UUID, query string, status int) musicPage {
	f.t.Helper()
	w := f.send(user, "discover/music?"+query, nil)
	if w.Code != status || w.Header().Get("Cache-Control") != "private, no-store" {
		f.t.Fatalf("%s: HTTP %d, want %d: %.300s", query, w.Code, status, w.Body.String())
	}
	var page musicPage
	if status == 200 {
		if err := json.Unmarshal(w.Body.Bytes(), &page); err != nil {
			f.t.Fatal(err)
		}
		if !strings.Contains(w.Body.String(), `"results":[`) {
			f.t.Fatal("no results list")
		}
	}
	return page
}

func musicIDs(page musicPage) (ids []string) {
	for _, r := range page.Results {
		ids = append(ids, r.MBID)
	}
	return ids
}

func TestDiscoverMusicLooksLocallyFirst(t *testing.T) {
	act := catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, MBID: uuid.NewString(), Title: "Fixture Artist"}, Weight: 9}
	album := catalog.Record{Identity: catalog.Identity{Kind: catalog.Album, MBID: uuid.NewString(), Title: "Harbour", Artist: act.Title, ArtistMBIDs: []string{act.MBID}}, Weight: 5}
	song := catalogSong(act.MBID, "Copper Sky")
	song.Album, song.AlbumMBID, song.ReleaseDate, song.Weight = album.Title, album.MBID, "2026-08-10", 6
	live := &fakeLive{}
	f := newCatalogFixture(t, CatalogOptions{MetadataIndex: sourceIndex(t, act, album, song), LiveMusic: live.search})

	// The same recording in the Library: another account's copy, an unverified
	// match and then this account's two verified copies.
	f.owned(song)
	f.mustExec(`UPDATE user_library SET user_id=$1`, f.other)
	unverified := f.owned(song)
	f.mustExec(`UPDATE tracks SET mb_verified=false WHERE id=$1`, unverified)
	page := f.music(f.account, "q=copper+sky", 200)
	if len(page.Results) != 1 || page.Results[0].TrackID != 0 {
		t.Fatalf("somebody else's or an unverified copy: %+v", page.Results)
	}
	mine := f.owned(song)
	f.owned(song)
	w := f.send(f.account, "discover/music?q=copper+sky", nil)
	want := `{"source":"index","asOf":"2026-01-01T08:00:00Z","match":"strong","liveAvailable":true,"partial":false,"hasMore":false,"results":[{"kind":"song","mbid":"` + song.MBID +
		`","title":"Copper Sky","artist":"Fixture Artist","artistMbids":["` + act.MBID + `"],"album":"Harbour","albumMbid":"` + album.MBID +
		`","durationMs":36000,"releaseDate":"2026-08-10","version":"","coverGroupMbid":"` + album.MBID + `","trackId":` + jsonNumber(mine) + `,"indexRef":"`
	if body := w.Body.String(); !strings.HasPrefix(body, want) || !strings.HasSuffix(strings.TrimSpace(body), `"}]}`) {
		t.Fatalf("unexpected body:\n%s\nwant\n%s…", body, want)
	}
	var sources catalog.Sources
	f.request(f.account, "recordings/"+song.MBID+"/sources?indexRef="+f.music(f.account, "q=copper+sky", 200).Results[0].IndexRef, nil, 200, &sources)
	if sources.Recording.MBID != song.MBID {
		t.Fatalf("the reference opened %+v", sources.Recording)
	}
	page = f.music(f.account, "q=fixture+artist&kind=all", 200)
	if !slices.Equal(musicIDs(page), []string{act.MBID, song.MBID, album.MBID}) || page.Results[0].CoverGroupMBID != "" ||
		page.Results[2].CoverGroupMBID != album.MBID || page.Results[2].IndexRef != "" || page.Results[2].ReleaseType != "" {
		t.Fatalf("all kinds: %+v", page.Results)
	}
	for query, id := range map[string]string{
		"kind=song&q=fixture+artist": song.MBID, "kind=album&q=harbour": album.MBID, "kind=artist&q=fixture": act.MBID,
		"kind=song&artistMbid=" + act.MBID: song.MBID, "kind=album&artistMbid=" + act.MBID: album.MBID, "kind=song&q=copper&artistMbid=" + act.MBID: song.MBID,
	} {
		if page := f.music(f.account, query, 200); !slices.Equal(musicIDs(page), []string{id}) || page.Source != "index" || page.Match != "strong" {
			t.Errorf("%s: %+v", query, page)
		}
	}
	for _, query := range []string{
		"", "q=", "q=+", "kind=song", "q=a&q=b", "q=a&kind=upload", "q=a&limit=0", "q=a&limit=51", "q=a&limit=05", "q=a&offset=201", "q=a&offset=-1",
		"q=" + strings.Repeat("a", 161), "q=a%00", "q=%ff", "q=a&albumMbid=" + album.MBID, "q=a&artistMbid=" + act.MBID, "artistMbid=" + act.MBID,
		"kind=artist&artistMbid=" + act.MBID, "kind=song&artistMbid=Fixture+Artist", "q=a&live=0", "q=a&live=true", "q=a&live=1&offset=20",
	} {
		if w := f.send(f.account, "discover/music?"+query, nil); w.Code != 400 || !strings.Contains(w.Body.String(), "INVALID_REQUEST") {
			t.Errorf("%.60s: %d %s", query, w.Code, w.Body)
		}
	}
	anonymous := httptest.NewRecorder()
	f.router.ServeHTTP(anonymous, httptest.NewRequest(http.MethodGet, "/api/v1/discover/music?q=copper", nil))
	if anonymous.Code != 401 {
		t.Errorf("anonymous: %d", anonymous.Code)
	}
	if len(live.calls) != 0 {
		t.Fatalf("local answers and refused requests asked MusicBrainz %v", live.calls)
	}

	// Installed apps still see that nothing is published.
	old := f.request(f.account, "search?q=copper", nil, 404, nil)
	if !strings.Contains(old.Body.String(), "CATALOG_NOT_PUBLISHED") || old.Header().Get("X-SoundQ-Sources") != "recordings" {
		t.Fatalf("catalog search changed: %s", old.Body)
	}

	// Once published, the catalog answers, and the index isn't consulted.
	newer, wide := catalogSong(act.MBID, "Tin Roof"), catalogSong(act.MBID, "Zinc")
	newer.ReleaseDate, wide.ReleaseDate, wide.Weight = "2026-01-01", "2001", 30
	same := catalogSong(act.MBID, "Alloy")
	same.ReleaseDate = newer.ReleaseDate
	f.importRows(0, 9, act, newer, wide, same)
	grant := f.grant(newer, true)
	page = f.music(f.account, "q=tin+roof", 200)
	if page.Source != "catalog" || page.Match != "strong" || !slices.Equal(musicIDs(page), []string{newer.MBID}) || page.Results[0].IndexRef != "" ||
		page.Results[0].SourceID != grant.SourceID || !page.Results[0].CanSave {
		t.Fatalf("published: %+v", page)
	}
	if page = f.music(f.account, "kind=song&artistMbid="+act.MBID, 200); !slices.Equal(musicIDs(page), []string{wide.MBID, same.MBID, newer.MBID}) {
		t.Fatalf("widest, then newest, then title: %+v", page.Results)
	}
	var list catalog.Page
	if f.request(f.account, "search?kind=song&artistMbid="+act.MBID, nil, 200, &list); list.Results[2].MBID != wide.MBID {
		t.Fatalf("catalog search stopped listing newest first: %+v", list.Results)
	}
	if page = f.music(f.account, "q=copper+sky", 200); page.Source != "musicbrainz" || page.Match != "none" || !slices.Equal(live.calls, []string{"song", "artist", "album"}) {
		t.Fatalf("read the index behind a publication: %+v, asked %v", page, live.calls)
	}
	// A catalog that can't be read is an outage, even with an index at hand.
	f.mustExec(`ALTER TABLE catalog_entries RENAME TO catalog_entries_lost`)
	live.calls = nil
	w = f.send(f.account, "discover/music?q=tin+roof", nil)
	f.mustExec(`ALTER TABLE catalog_entries_lost RENAME TO catalog_entries`)
	if w.Code != 503 || !strings.Contains(w.Body.String(), "MUSIC_UNAVAILABLE") || strings.Contains(w.Body.String(), "tin") || len(live.calls) != 0 {
		t.Fatalf("broken publication: %d %s, asked %v", w.Code, w.Body, live.calls)
	}
}

func jsonNumber(n int64) string { b, _ := json.Marshal(n); return string(b) }

func TestDiscoverMusicAsksMusicBrainzOnlyForMisses(t *testing.T) {
	local, fresh := catalogSong(uuid.NewString(), "Copper Sky"), catalogSong(uuid.NewString(), "Brand New")
	act := catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, MBID: fresh.ArtistMBIDs[0], Title: "Brand"}, Weight: 100}
	release := catalog.Record{Identity: catalog.Identity{Kind: catalog.Album, MBID: uuid.NewString(), Title: "Brand New", Artist: "Somebody", ArtistMBIDs: []string{uuid.NewString()}}, ReleaseType: "EP"}
	live := &fakeLive{rows: map[string][]catalog.Record{"song": {fresh}, "artist": {act}, "album": {release}}, fail: map[string]error{}}
	f := newCatalogFixture(t, CatalogOptions{MetadataIndex: sourceIndex(t, local), LiveMusic: live.search})
	track := f.owned(fresh)
	asked := func(want ...string) {
		t.Helper()
		if !slices.Equal(live.calls, want) {
			t.Fatalf("asked %v; want %v", live.calls, want)
		}
		live.calls = nil
	}

	page := f.music(f.account, "q=brand+new", 200)
	if page.Source != "musicbrainz" || page.AsOf != nil || page.Match != "strong" || page.Partial || page.LiveAvailable || page.Results[0].MBID != fresh.MBID || page.Results[0].TrackID != track {
		t.Fatalf("live answer: %+v", page)
	}
	asked("song", "artist", "album")

	// Later pages are cut from the same list.
	if i := slices.Index(musicIDs(page), release.MBID); i < 0 || page.Results[i].ReleaseType != "EP" {
		t.Fatalf("release type: %+v", page.Results)
	}
	first, second := f.music(f.account, "q=brand+new&limit=1", 200), f.music(f.account, "q=brand+new&limit=2&offset=1", 200)
	if !first.HasMore || second.HasMore || !slices.Equal(append(musicIDs(first), musicIDs(second)...), musicIDs(page)) {
		t.Fatalf("pages %v then %v of %v", musicIDs(first), musicIDs(second), musicIDs(page))
	}
	live.calls = nil

	// Asked directly, for one kind, and only the first page.
	page = f.music(f.account, "q=copper+sky&live=1&kind=song&limit=1", 200)
	if page.Source != "musicbrainz" || page.HasMore || !slices.Equal(musicIDs(page), []string{fresh.MBID}) {
		t.Fatalf("live: %+v", page)
	}
	asked("song")
	f.music(f.account, "live=1&kind=album&artistMbid="+act.MBID, 200)
	asked("album")

	// A busy reply ends the attempt and keeps what already arrived.
	live.fail["artist"] = musicbrainz.ErrCatalogBusy
	page = f.music(f.account, "q=brand+new&limit=1", 200)
	if !page.Partial || page.HasMore || page.Match != "strong" {
		t.Fatalf("partly busy: %+v", page)
	}
	asked("song", "artist")
	// Another failure says nothing about the next kind.
	live.fail["artist"] = errors.New("malformed")
	if page = f.music(f.account, "q=brand+new", 200); !page.Partial {
		t.Fatal("hid a failed kind")
	}
	asked("song", "artist", "album")

	// Busy to the end: local rows stay, a local miss stays a miss.
	f.router.catalog.liveBudget = 20 * time.Millisecond
	live.fail["song"] = musicbrainz.ErrCatalogBusy
	page = f.music(f.account, "q=copper+sky&live=1", 200)
	if !page.Partial || page.Source != "index" || !page.LiveAvailable || !slices.Equal(musicIDs(page), []string{local.MBID}) {
		t.Fatalf("outage erased local rows: %+v", page)
	}
	page = f.music(f.account, "q=brand+new", 200)
	if !page.Partial || page.Source != "index" || page.Match != "none" || !page.LiveAvailable || len(page.Results) != 0 {
		t.Fatalf("busy miss: %+v", page)
	}
	live.calls = nil
	f.music(f.account, "q=brand+new&live=1", 503)
	asked("song")

	// An index that stops working leaves MusicBrainz, marked as incomplete.
	f.router.catalog.MetadataIndex.Close()
	live.fail = nil
	if page = f.music(f.account, "q=copper+sky", 200); page.Source != "musicbrainz" || !page.Partial {
		t.Fatalf("unreadable index: %+v", page)
	}
	live.fail = map[string]error{"song": musicbrainz.ErrCatalogBusy}
	f.music(f.account, "q=copper+sky", 503)
}

func TestDiscoverMusicWithoutSources(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	f.music(f.account, "q=copper+sky", 503)
	f.music(f.account, "q=copper+sky&live=1", 503)
	f.importRows(0, 9, catalogSong(uuid.NewString(), "Copper Sky"))
	if page := f.music(f.account, "q=copper+sky", 200); page.Source != "catalog" || page.LiveAvailable || len(page.Results) != 1 {
		t.Fatalf("catalog alone: %+v", page)
	}
	if page := f.music(f.account, "q="+url.QueryEscape("없는 노래"), 200); page.Match != "none" || page.Partial || page.LiveAvailable {
		t.Fatalf("catalog miss: %+v", page)
	}
}
