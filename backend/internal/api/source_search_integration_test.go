package api

import (
	"bytes"
	"context"
	"errors"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
	"github.com/openmusicplayer/backend/internal/discovery"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/slskd"
)

func sourceIndex(t *testing.T, records ...catalog.Record) *metadataindex.Index {
	t.Helper()
	path := filepath.Join(t.TempDir(), "music.sqlite")
	if _, err := metadataindex.Build(t.Context(), path, bytes.NewReader(catalogtest.Feed(0, 8, records...))); err != nil {
		t.Fatal(err)
	}
	index, err := metadataindex.Open(t.Context(), path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { index.Close() })
	return index
}

func TestSourceSearchWithoutPublication(t *testing.T) {
	song := catalogSong(uuid.NewString(), "Copper Sky")
	album := catalog.Record{Identity: catalog.Identity{MBID: uuid.NewString(), Kind: catalog.Album, Title: "Copper Sky", Artist: "Album Artist"}}
	web, offers, peers := 0, 0, 0
	accounts := map[uuid.UUID]bool{}
	f := newCatalogFixture(t, CatalogOptions{
		MetadataIndex: sourceIndex(t, song, album),
		Lookup: func(_ context.Context, record catalog.Record) ([]catalog.Source, bool) {
			web++
			if record.MBID != song.MBID || record.Title != song.Title {
				t.Fatal("unbound web lookup")
			}
			return []catalog.Source{{URL: "https://soundcloud.com/fixture/sky", Match: "candidate", CanSave: true, TrackID: 44}, {URL: "https://example.invalid/other"}}, false
		},
		Offers: func(_ context.Context, artist, title string) ([]ReleaseOffer, bool, error) {
			offers++
			if artist != album.Artist || title != album.Title {
				t.Fatal("guessed the release")
			}
			return []ReleaseOffer{{Title: "Album Artist - Copper Sky", Indexer: "Fixture", SizeBytes: 12345}}, false, nil
		},
		PeerAccounts: accounts, PeerSearch: func(_ context.Context, item catalog.Record) ([]slskd.Listing, bool, error) {
			peers++
			if item.MBID != song.MBID || item.Artist != song.Artist || item.Title != song.Title {
				t.Fatal("used private or unselected metadata")
			}
			return []slskd.Listing{{Format: "flac", SizeBytes: 12345}}, true, nil
		},
	})
	accounts[f.account] = true
	f.router.podcastsEnabled = true
	first, second := f.owned(song), f.owned(song)
	f.mustExec(`UPDATE tracks SET title='private notes' WHERE id=$1`, first)
	f.playlist(first, second)
	for _, query := range []string{"search?q=sky", "releases"} {
		response := f.request(f.account, query, nil, 404, nil)
		if response.Header().Get("X-SoundQ-Sources") != "rss, recordings" || !strings.Contains(response.Body.String(), "CATALOG_NOT_PUBLISHED") ||
			!strings.Contains(strings.Join(response.Header().Values("Access-Control-Expose-Headers"), ","), "X-SoundQ-Sources") {
			t.Fatal("snapshot must augment the real missing-publication fallback, not replace it")
		}
	}
	for _, q := range []string{"", "q=Sky", "kind=artist&q=Sky", "kind=song&q=Sky&limit=51", "kind=album&q=Sky&q=Rock", "kind=song&q=Sky&artistMbid=" + song.ArtistMBIDs[0]} {
		f.request(f.account, "source-search?"+q, nil, 400, nil)
	}
	search := "source-search?q=Sky&limit=20&offset=0&kind="
	pick := func(row catalog.Record) string {
		var page catalog.Page
		f.request(f.account, search+row.Kind, nil, 200, &page)
		if !page.OffersEnabled || page.Sequence != 8 || page.HasMore || len(page.Results) != 1 || page.Results[0].MBID != row.MBID || page.Results[0].TrackID != 0 || page.Results[0].IndexRef == "" {
			t.Fatalf("bad public result: %+v", page)
		}
		return page.Results[0].IndexRef
	}
	ref, albumRef := pick(song), pick(album)
	path := "recordings/" + song.MBID + "/"
	sources := path + "sources?indexRef=" + ref
	var local, other catalog.Sources
	f.request(f.account, sources, nil, 200, &local)
	f.request(f.other, sources, nil, 200, &other)
	if len(local.Sources) != 2 || local.Sources[0].TrackID != first || local.Sources[1].TrackID != second || len(other.Sources) != 0 || other.SoulseekSearchID != "" ||
		local.Recording.IndexRef != ref || !catalog.ValidID(local.SoulseekSearchID) || local.Recording.Title != song.Title || local.Recording.CanSave {
		t.Fatalf("wrong comparison: %+v, %+v", local, other)
	}
	f.request(f.account, path+"sources?lookup=providers&indexRef="+albumRef, nil, 409, nil)
	releases := "release-groups/" + album.MBID + "/offers?indexRef="
	f.request(f.account, releases+ref, nil, 409, nil)
	post := map[string]string{"searchId": local.SoulseekSearchID, "indexRef": ref}
	f.request(f.other, path+"soulseek", post, 404, nil)
	f.request(f.account, path+"soulseek", map[string]string{"searchId": local.SoulseekSearchID, "indexRef": albumRef}, 409, nil)
	if web+offers+peers != 0 {
		t.Fatal("passive or mismatched selection contacted provider")
	}
	var online catalog.Sources
	f.request(f.account, sources+"&lookup=providers", nil, 200, &online)
	if len(online.Sources) != 3 || online.Sources[2].URL == "" || online.Sources[2].TrackID != 0 || online.Sources[2].CanSave || online.Sources[2].Audio != nil {
		t.Fatalf("bad link: %+v", online)
	}
	f.request(f.account, path+"reject", map[string]string{"sourceId": online.Sources[2].SourceID}, 409, nil)
	if res := f.request(f.account, releases+albumRef, nil, 200, nil); !strings.Contains(res.Body.String(), `"indexer":"Fixture"`) {
		t.Fatal("no approved release metadata")
	}
	if web != 1 || offers != 1 || peers != 0 {
		t.Fatal("independent actions were coupled")
	}
	var got peerResults
	res := f.request(f.account, path+"soulseek", post, 200, &got)
	if got.RecordingMBID != song.MBID || got.SearchID != local.SoulseekSearchID || !got.Partial || len(got.Listings) != 1 || got.Listings[0].SizeBytes != 12345 || peers != 1 {
		t.Fatalf("wrong response: %+v", got)
	}
	for _, raw := range []string{"sourceId", "url", "peer", "username", "trackId", "private notes", "canSave", "indexRef"} {
		if strings.Contains(res.Body.String(), raw) {
			t.Fatalf("search disclosed %s", raw)
		}
	}
	f.importRows(0, 1, song, album)
	f.request(f.account, search+"song", nil, 409, nil)
	f.request(f.account, sources+"&lookup=providers", nil, 409, nil)
	f.request(f.account, path+"soulseek", post, 409, nil)
	f.request(f.account, releases+albumRef, nil, 409, nil)
	if web != 1 || offers != 1 || peers != 1 {
		t.Fatal("used a retired snapshot")
	}
	f.count("user_library", 2)
	f.count("playlist_tracks", 2)
	f.count("download_jobs", 0)
	f.count("catalog_source_rejections", 0)
}

func TestPeerListingAdmissionAndFreshness(t *testing.T) {
	song := catalogSong(uuid.NewString(), "Copper Sky")
	live := catalogSong(song.ArtistMBIDs[0], song.Title)
	live.Version = "live"
	accounts := map[uuid.UUID]bool{}
	calls := 0
	var change func()
	f := newCatalogFixture(t, CatalogOptions{PeerAccounts: accounts, PeerSearch: func(ctx context.Context, r catalog.Record) ([]slskd.Listing, bool, error) {
		calls++
		if r.MBID != song.MBID || r.Title != "Copper Sky" || ctx.Err() != nil {
			t.Fatal("wrong dispatched selection")
		}
		if change != nil {
			change()
			return []slskd.Listing{{Format: "mp3", SizeBytes: 10}}, false, nil
		}
		if calls == 1 {
			return nil, false, errors.New("private failure")
		}
		return nil, false, nil
	}})
	accounts[f.account], accounts[f.other] = true, true
	f.importRows(0, 1, song, live)
	path := "recordings/" + song.MBID + "/"
	var page, alt catalog.Sources
	f.request(f.account, path+"sources", nil, 200, &page)
	f.request(f.account, "recordings/"+live.MBID+"/sources", nil, 200, &alt)
	if !catalog.ValidID(page.SoulseekSearchID) || alt.SoulseekSearchID != "" {
		t.Fatal("ineligible search")
	}
	id := page.SoulseekSearchID
	body := map[string]string{"searchId": id}
	post := path + "soulseek"
	for _, bad := range []string{`{}`, `{"searchId":"bad"}`, `{"searchId":"` + id + `","q":"arbitrary"}`, `{"searchId":"` + id + `","searchId":"` + id + `"}`, `{"searchId":"` + id + `","indexRef":""}`} {
		f.request(f.account, post, bad, 400, nil)
	}
	f.request(f.account, post+"?q=test", body, 400, nil)
	f.request(f.other, post, body, 409, nil)
	f.request(f.account, "recordings/"+live.MBID+"/soulseek", body, 409, nil)
	f.request(f.account, post, map[string]string{"searchId": uuid.NewString()}, 409, nil)
	w := httptest.NewRecorder()
	f.router.ServeHTTP(w, httptest.NewRequest("POST", "/api/v1/catalog/"+post, nil))
	if w.Code != 401 || calls != 0 {
		t.Fatal("unauthorized search")
	}
	if r := f.request(f.account, post, body, 503, nil); strings.Contains(r.Body.String(), "private") {
		t.Fatal("leaked upstream error")
	}
	if r := f.request(f.account, post, body, 200, nil); !strings.Contains(r.Body.String(), `"listings":[]`) {
		t.Fatal("empty results indistinguishable from failure")
	}
	f.request(f.account, path+"save", map[string]string{"sourceId": id}, 404, nil)
	change = func() { song.Title = "Superseded"; f.importRows(1, 2, song) }
	f.request(f.account, post, body, 409, nil)
	f.request(f.account, post, body, 409, nil)
	if calls != 3 {
		t.Fatal("stale recording was dispatched")
	}
	f.count("user_library", 0)
	f.count("download_jobs", 0)
	f.count("catalog_grants", 0)
}

func TestSourceSearchKeepsPrivatePicksLocal(t *testing.T) {
	artist := catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, Title: "Fixture Artist", MBID: uuid.NewString()}}
	song := catalogSong(artist.MBID, "Copper Sky")
	song.ReleaseDate = "2016-01-01"
	accounts := map[uuid.UUID]bool{}
	peerCalls := 0
	f := newCatalogFixture(t, CatalogOptions{
		MetadataIndex: sourceIndex(t, artist, song), PeerAccounts: accounts,
		PeerSearch: func(_ context.Context, record catalog.Record) ([]slskd.Listing, bool, error) {
			peerCalls++
			if record.MBID != song.MBID || record.Title != song.Title || record.Artist != song.Artist {
				t.Fatal("forwarded private history instead of the selected public credit")
			}
			return nil, false, nil
		},
		Lookup: func(context.Context, catalog.Record) ([]catalog.Source, bool) {
			t.Fatal("personal picks dispatched a web search")
			return nil, false
		},
		Offers: func(context.Context, string, string) ([]ReleaseOffer, bool, error) {
			t.Fatal("personal picks dispatched a release search")
			return nil, false, nil
		},
	})
	accounts[f.account] = true
	provider := &tasteProvider{artist: uuid.New()}
	f.router.catalog.TasteOnline = discovery.NewTasteService(f.db, provider)
	before := profileOf(t, f, f.account, `{"revision":"none","songs":[{"artist":"fixture artist","title":"Private reference","weight":88}]}`)
	page := picksOf(t, f, f.account)
	if page.Source != "index" || len(page.Songs) != 1 || page.Songs[0].MBID != song.MBID || page.Songs[0].IndexRef != "" || page.Songs[0].SourceID != "" {
		t.Fatal("a private suggestion must remain metadata only", page)
	}
	var public catalog.Page
	f.request(f.account, "source-search?kind=song&q=Copper", nil, 200, &public)
	if len(public.Results) != 1 {
		t.Fatal("missing manual local result")
	}
	path := "recordings/" + song.MBID + "/"
	ref := page.IndexRefs[song.MBID]
	if ref == "" || len(page.IndexRefs) != 1 || ref != public.Results[0].IndexRef {
		t.Fatal("the exact recording is not addressable from this recommendation")
	}
	var choices catalog.Sources
	f.request(f.account, path+"sources?indexRef="+ref, nil, 200, &choices)
	if peerCalls != 0 {
		t.Fatal("passive read disclosed a search")
	}
	f.request(f.account, path+"soulseek", map[string]string{"searchId": choices.SoulseekSearchID, "indexRef": ref}, 200, nil)
	after := profileOf(t, f, f.account, nil)
	if peerCalls != 1 || after.Revision != before.Revision || after.Online != 0 || !before.CanMatch || !after.CanMatch || len(provider.matches)+provider.feeds != 0 {
		t.Fatal("explicit search changed taste or online matching consent")
	}
	f.count("download_jobs", 0)
	f.count("user_library", 0)
}

func TestSourceSearchDisabledByDefault(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	song := catalogSong(uuid.NewString(), "Copper Sky")
	if res := f.request(f.account, "search?q=Sky", nil, 404, nil); res.Header().Get("X-SoundQ-Sources") != "" {
		t.Fatal("unconfigured capability")
	}
	f.request(f.account, "source-search?q=Sky&kind=song", nil, 404, nil)
	f.importRows(0, 1, song)
	path := "recordings/" + song.MBID + "/"
	if res := f.request(f.account, path+"sources", nil, 200, nil); strings.Contains(res.Body.String(), "soulseek") {
		t.Fatal("disabled search advertised")
	}
	f.request(f.account, path+"soulseek", map[string]string{"searchId": uuid.NewString()}, 404, nil)
}
