package musicbrainz

import (
	"context"
	"errors"
	"net/http"
	"reflect"
	"strings"
	"testing"

	"github.com/openmusicplayer/backend/internal/catalog"
)

const (
	musicSong  = "33333333-3333-4333-8333-333333333333"
	musicOther = "44444444-4444-4444-8444-444444444444"
)

func TestSearchMusicProjectsOneCachedPage(t *testing.T) {
	isolateFixtureBudgets(t)
	release := func(title, status, date, group, types string) string {
		return `{"title":"` + title + `","status":"` + status + `","date":"` + date + `","release-group":{"id":"` + group + `","title":"` + title + `","secondary-types":` + types + `}}`
	}
	bodies := map[string]string{
		"/ws/2/recording": `{"count":2,"offset":0,"recordings":[{"id":"` + musicSong + `","title":"Low Tide","disambiguation":"live","length":141285,"video":null,"first-release-date":"2026-08-10",` + discoverBrowseCredit + `,"releases":[` +
			release("Party Mix", "Official", "2020", musicOther, `["Compilation"]`) + `,` + release("Leak", "Bootleg", "2019", musicOther, `[]`) + `,` + release("Lantern", "Official", "2026-08-10", discoverBrowseGroup, `[]`) + `]},` +
			`{"id":"` + musicOther + `","title":"Low Tide","video":true,` + discoverBrowseCredit + `}]}`,
		"/ws/2/release-group": `{"count":1,"offset":0,"release-groups":[{"id":"` + discoverBrowseGroup + `","title":"Lantern","primary-type":"EP","count":4,"first-release-date":"2026",` + discoverBrowseCredit + `}]}`,
		"/ws/2/artist":        `{"count":1,"offset":0,"artists":[{"id":"` + discoverBrowseArtist + `","name":"Lanterns","score":97,"disambiguation":"band","aliases":[{"name":"등불"}]}]}`,
	}
	var queries []string
	client := NewClientWithTransport(fixturePublicCache(t), fixtureTransport(func(r *http.Request) (*http.Response, error) {
		q := r.URL.Query()
		if q.Get("limit") != "25" || q.Get("offset") != "0" || bodies[r.URL.Path] == "" {
			t.Errorf("unexpected request %s", r.URL)
		}
		queries = append(queries, q.Get("query"))
		return fixtureResponse(200, bodies[r.URL.Path]), nil
	}))
	credits := []string{"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", discoverBrowseArtist}
	for _, tc := range []struct {
		kind, text, artist, query string
		want                      catalog.Record
	}{
		{"song", `low & "tide`, "", `(recording:"low" OR artist:"low") AND (recording:"\"tide" OR artist:"\"tide")`, catalog.Record{Weight: 3, Identity: catalog.Identity{
			Kind: "song", MBID: musicSong, Title: "Low Tide", Artist: "Credited Alias & Selected artist", ArtistMBIDs: credits,
			Album: "Lantern", AlbumMBID: discoverBrowseGroup, Version: "live", DurationMS: 141285, ReleaseDate: "2026-08-10"}}},
		{"album", "lantern OR x", discoverBrowseArtist, `releasegroup:"lantern OR x" AND arid:` + discoverBrowseArtist, catalog.Record{Weight: 4, ReleaseType: "EP", Identity: catalog.Identity{
			Kind: "album", MBID: discoverBrowseGroup, Title: "Lantern", Artist: "Credited Alias & Selected artist", ArtistMBIDs: credits, ReleaseDate: "2026"}}},
		{"artist", "!!!", "", `(artist:"!!!" OR alias:"!!!")`, catalog.Record{Weight: 97, Aliases: []string{"등불"}, Identity: catalog.Identity{
			Kind: "artist", MBID: discoverBrowseArtist, Title: "Lanterns", Version: "band"}}},
	} {
		for range 2 {
			rows, err := client.SearchMusic(t.Context(), tc.kind, tc.text, tc.artist)
			if err != nil || len(rows) != 1 || !reflect.DeepEqual(rows[0], tc.want) {
				t.Fatalf("%s: %+v, %v", tc.kind, rows, err)
			}
		}
		if got := queries[len(queries)-1]; got != tc.query {
			t.Errorf("%s asked %s; want %s", tc.kind, got, tc.query)
		}
	}
	if len(queries) != 3 {
		t.Fatalf("%d requests for three cached pages", len(queries))
	}
}

func TestSearchMusicRefusesUnusableAnswers(t *testing.T) {
	withFixtureClock(t, func(t *testing.T) {
		status, body, calls := 200, "", 0
		client := NewClientWithTransport(nil, fixtureTransport(func(*http.Request) (*http.Response, error) {
			calls++
			return fixtureResponse(status, body), nil
		}))
		page := func(row string) string { return `{"count":1,"offset":0,"recordings":[` + row + `]}` }
		for name, bad := range map[string]string{
			"no list":          `{"count":0,"offset":0}`,
			"no ID":            page(`{"title":"Low Tide",` + discoverBrowseCredit + `}`),
			"no title":         page(`{"id":"` + musicSong + `",` + discoverBrowseCredit + `}`),
			"no credit":        page(`{"id":"` + musicSong + `","title":"Low Tide"}`),
			"somebody else":    page(`{"id":"` + musicSong + `","title":"Low Tide","artist-credit":[{"artist":{"id":"` + musicOther + `","name":"Selected artist"}}]}`),
			"malformed credit": page(`{"id":"` + musicSong + `","title":"Low Tide","artist-credit":[{"artist":{"id":"1"}},` + strings.TrimPrefix(discoverBrowseCredit, `"artist-credit":[`) + `}`),
		} {
			body = bad
			if rows, err := client.SearchMusic(t.Context(), "song", "", discoverBrowseArtist); err == nil {
				t.Errorf("%s: accepted %+v", name, rows)
			}
		}
		body = `{"count":0,"offset":0,"recordings":[]}`
		if rows, err := client.SearchMusic(t.Context(), "song", "nothing", ""); err != nil || len(rows) != 0 {
			t.Errorf("an empty list is an answer: %v, %v", rows, err)
		}
		status = 503
		if _, err := client.SearchMusic(t.Context(), "song", "busy", ""); !errors.Is(err, ErrCatalogBusy) {
			t.Errorf("busy: %v", err)
		}
		before := calls
		ctx, cancel := context.WithCancel(t.Context())
		cancel()
		for _, bad := range [][3]string{{"song", " ", ""}, {"artist", "a", discoverBrowseArtist}, {"song", "a", "Selected artist"}, {"upload", "a", ""}} {
			if _, err := client.SearchMusic(t.Context(), bad[0], bad[1], bad[2]); !errors.Is(err, ErrInvalidDiscoverBrowse) {
				t.Errorf("%v: %v", bad, err)
			}
		}
		if _, err := client.SearchMusic(ctx, "song", "gone", ""); !errors.Is(err, context.Canceled) || calls != before {
			t.Errorf("sent %d invalid or canceled requests: %v", calls-before, err)
		}
	})
}
