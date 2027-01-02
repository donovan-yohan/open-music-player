package api

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	ct "github.com/openmusicplayer/backend/internal/catalog/catalogtest"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
)

type fakeReleases struct {
	editions   []musicbrainz.DiscoverEdition
	total      int
	tracklists map[string]*musicbrainz.DiscoverEditionTracklist
	err        error
	listed     []string
	opened     []string
	refusals   int // busy replies before each answer
	refused    int
}

func (r *fakeReleases) busy() bool {
	if r.refused < r.refusals {
		r.refused++
		return true
	}
	r.refused = 0
	return false
}

func (r *fakeReleases) BrowseReleaseGroupEditions(_ context.Context, group uuid.UUID, limit, offset int) (*musicbrainz.DiscoverBrowsePage[musicbrainz.DiscoverEdition], error) {
	if limit != musicbrainz.DiscoverBrowseMaxLimit || offset != 0 {
		return nil, musicbrainz.ErrInvalidDiscoverBrowse
	}
	if r.busy() {
		return nil, musicbrainz.ErrCatalogBusy
	}
	r.listed = append(r.listed, group.String())
	return &musicbrainz.DiscoverBrowsePage[musicbrainz.DiscoverEdition]{Results: r.editions, Total: max(r.total, len(r.editions))}, r.err
}

func (r *fakeReleases) GetEditionTracklist(_ context.Context, id uuid.UUID) (*musicbrainz.DiscoverEditionTracklist, error) {
	if r.busy() {
		return nil, musicbrainz.ErrCatalogBusy
	}
	r.opened = append(r.opened, id.String())
	if list := r.tracklists[id.String()]; list != nil {
		return list, nil
	}
	return nil, errors.New("unreadable tracklist")
}

func TestDiscoverReleasePage(t *testing.T) {
	group, artist := uuid.NewString(), uuid.NewString()
	edition := func(date, country string, formats ...string) musicbrainz.DiscoverEdition {
		return musicbrainz.DiscoverEdition{ReleaseMBID: uuid.NewString(), ReleaseGroupMBID: group, Title: "Lantern (CD)", Artist: "Act", Status: "Official",
			Date: date, Country: country, Formats: formats, DiscCount: 1, CoverArtURL: "https://fixture.invalid/front",
			Group: musicbrainz.DiscoverEditionGroup{Title: "Lantern", Artist: "Act", ReleaseType: "EP", FirstReleaseDate: "2026-08-10", ArtistCredits: []musicbrainz.ArtistCredit{{MBID: artist, Name: "Act"}}}}
	}
	later, original, busy := edition("2026-09-22", "KR", "CD"), edition("2026-08-10", "XW", "Digital Media"), edition("2027-01-01", "JP")
	eight := 8
	later.ListedTracks = &eight
	first, second := catalogSong(artist, "Low Tide"), catalogSong(artist, "Undertow")
	length := 141285
	track := func(disc, position int, kind, title, recording string) musicbrainz.DiscoverEditionTrack {
		return musicbrainz.DiscoverEditionTrack{DiscPosition: disc, TrackPosition: position, Number: "A", Kind: kind, Title: title, Artist: "Act", RecordingMBID: recording, Duration: &length}
	}
	open := func(e musicbrainz.DiscoverEdition, tracks ...musicbrainz.DiscoverEditionTrack) *musicbrainz.DiscoverEditionTracklist {
		return &musicbrainz.DiscoverEditionTracklist{DiscoverEdition: e, TrackCount: len(tracks), Tracks: tracks}
	}
	stranger := edition("2026-08-10", "XW")
	stranger.ReleaseGroupMBID = uuid.NewString()
	unlisted := edition("2027-02-01", "US", "12\" Vinyl")
	releases := &fakeReleases{editions: []musicbrainz.DiscoverEdition{later, original, busy}, tracklists: map[string]*musicbrainz.DiscoverEditionTracklist{
		// The same recording twice, a pregap and a data track all keep their place.
		original.ReleaseMBID: open(original, track(1, 0, "pregap", "Hidden", second.MBID), track(1, 1, "track", "Low Tide", first.MBID),
			track(1, 2, "track", "Low Tide again", first.MBID), track(2, 1, "data", "Video", "")),
		later.ReleaseMBID: open(later, track(1, 1, "track", "Undertow", second.MBID)), stranger.ReleaseMBID: open(stranger), unlisted.ReleaseMBID: open(unlisted),
	}}
	f := newCatalogFixture(t, CatalogOptions{Releases: releases})
	mine := f.owned(first)
	get := func(user uuid.UUID, query string, status int) (page releasePage) {
		t.Helper()
		w := f.send(user, "discover/releases/"+group+query, nil)
		if w.Code != status || w.Header().Get("Cache-Control") != "private, no-store" {
			t.Fatalf("%q: HTTP %d, want %d: %s", query, w.Code, status, w.Body)
		}
		if code := map[int]string{400: "INVALID_REQUEST", 404: "NOT_FOUND", 503: "MUSIC_UNAVAILABLE"}[status]; !strings.Contains(w.Body.String(), code) {
			t.Fatalf("%q: %s", query, w.Body)
		}
		if status == 200 && json.Unmarshal(w.Body.Bytes(), &page) != nil {
			t.Fatal(w.Body)
		}
		return page
	}

	w := f.send(f.account, "discover/releases/"+group, nil)
	edition0 := `{"releaseMbid":"` + original.ReleaseMBID + `","date":"2026-08-10","country":"XW","formats":["Digital Media"],"disambiguation":"","discCount":1`
	want := `{"releaseGroupMbid":"` + group + `","title":"Lantern","artist":"Act","artistCredits":[{"mbid":"` + artist + `","name":"Act"}],"releaseType":"EP","releaseDate":"2026-08-10",` +
		`"edition":` + edition0 + `,"trackCount":2,"coverArtUrl":"https://fixture.invalid/front"},"editions":[{"releaseMbid":"` + later.ReleaseMBID + `","date":"2026-09-22","country":"KR","formats":["CD"],"disambiguation":"","discCount":1,"trackCount":8},` +
		edition0 + `},{"releaseMbid":"` + busy.ReleaseMBID + `","date":"2027-01-01","country":"JP","formats":[],"disambiguation":"","discCount":1}],"editionsTruncated":false,"tracks":[` +
		`{"disc":1,"position":0,"number":"A","kind":"pregap","title":"Hidden","artist":"Act","recordingMbid":"` + second.MBID + `","durationMs":141285},` +
		`{"disc":1,"position":1,"number":"A","kind":"track","title":"Low Tide","artist":"Act","recordingMbid":"` + first.MBID + `","durationMs":141285,"trackId":` + jsonNumber(mine) + `},` +
		`{"disc":1,"position":2,"number":"A","kind":"track","title":"Low Tide again","artist":"Act","recordingMbid":"` + first.MBID + `","durationMs":141285,"trackId":` + jsonNumber(mine) + `},` +
		`{"disc":2,"position":1,"number":"A","kind":"data","title":"Video","artist":"Act","durationMs":141285}]}`
	if got := strings.TrimSpace(w.Body.String()); w.Code != 200 || got != want {
		t.Fatalf("HTTP %d\n%s\nwant\n%s", w.Code, got, want)
	}
	if page := get(f.other, "", 200); page.Tracks[1].TrackID != 0 {
		t.Fatal("showed another account's copy")
	}
	if page := get(f.account, "?edition="+later.ReleaseMBID, 200); page.Edition.ReleaseMBID != later.ReleaseMBID || page.Title != "Lantern" || len(page.Editions) != 3 || page.Tracks[0].Title != "Undertow" {
		t.Fatalf("another edition: %+v", page)
	}

	// MusicBrainz turning each read away at first doesn't cost the page.
	releases.refusals = 2
	if page := get(f.account, "", 200); page.Edition.ReleaseMBID != original.ReleaseMBID || len(page.Tracks) != 4 {
		t.Fatalf("after a busy spell: %+v", page)
	}
	releases.refusals = 0

	releases.opened = nil
	get(f.account, "?edition="+stranger.ReleaseMBID, 404)
	for _, bad := range []string{"?edition=", "?edition=latest", "?edition=" + uuid.Nil.String(), "?q=a", "?edition=" + later.ReleaseMBID + "&edition=" + busy.ReleaseMBID} {
		get(f.account, bad, 400)
	}
	if len(releases.opened) != 0 {
		t.Fatalf("read %v for an edition known not to belong", releases.opened)
	}
	// A list that was cut short can't rule an edition out. The edition can.
	releases.total = 60
	get(f.account, "?edition="+stranger.ReleaseMBID, 404)
	if page := get(f.account, "?edition="+unlisted.ReleaseMBID, 200); !page.EditionsTruncated || page.Edition.ReleaseMBID != unlisted.ReleaseMBID {
		t.Fatalf("an edition past the list: %+v", page)
	}

	get(f.account, "?edition="+busy.ReleaseMBID, 503) // editions alone are not a page
	releases.editions, releases.total = nil, 0
	get(f.account, "", 404) // nothing to open, and a retry won't help
	releases.err = musicbrainz.ErrNotFound
	get(f.account, "", 404)
	releases.err = errors.New("private provider detail")
	get(f.account, "", 503)
	if w := f.send(f.account, "discover/releases/not-an-id", nil); w.Code != 400 {
		t.Fatalf("bad ID: %d", w.Code)
	}
}

// With a mounted file, a release page needs MusicBrainz only for what came out
// after it, or for a damaged row.
func TestDiscoverReleaseFromTheMountedFile(t *testing.T) {
	song := ct.RecordingID(1)
	disc := func(tracks ...any) any { return ct.Disc(1, "CD", tracks...) }
	original := ct.Edition(1, "2026-08-10", "XW", ct.Disc(1, "Digital Media", ct.Track(1, 1, nil), ct.Track(2, 2, nil)), ct.Disc(2, "CD", ct.Track(1, 1, ct.Object{"id": ct.RecordingID(99), "number": "B1"})))
	groups := []ct.Object{
		ct.ReleaseGroup(1, "EP", ct.Edition(2, "2026-09-22", "KR", disc(ct.Track(1, 2, nil))), original),
		ct.ReleaseGroup(2, "Single", ct.Edition(3, "2026-01-01", "US", disc(ct.Track(1, 3, nil)))), ct.ReleaseGroup(3, "Album", ct.Edition(4, "2026-01-01", "US")),
	}
	var albums []catalog.Record
	var rows []string
	for _, g := range groups {
		albums = append(albums, catalog.Record{Identity: catalog.Identity{Kind: catalog.Album, MBID: g["id"].(string), Title: "Lantern", Artist: "Act"}})
		rows = append(rows, ct.Exported(g)...)
	}
	rows = append(rows, `{"merged":["`+ct.GroupID(90)+`","`+ct.GroupID(1)+`"]}`, `{"merged":["`+ct.EditionID(90)+`","`+ct.EditionID(2)+`"]}`)
	path := filepath.Join(t.TempDir(), "music.sqlite")
	if _, err := metadataindex.BuildWithTracklists(t.Context(), path, bytes.NewReader(ct.Feed(0, 8, albums...)), bytes.NewReader(ct.Tracklists(8, rows...))); err != nil {
		t.Fatal(err)
	}
	index, err := metadataindex.Open(t.Context(), path)
	if err != nil {
		t.Fatal(err)
	}
	defer index.Close()

	newer := func(edition, group int) *musicbrainz.DiscoverEditionTracklist {
		return &musicbrainz.DiscoverEditionTracklist{DiscoverEdition: musicbrainz.DiscoverEdition{ReleaseMBID: ct.EditionID(edition), ReleaseGroupMBID: ct.GroupID(group), Title: "Newer", DiscCount: 1, Status: "Official", Date: "2026-12-30"}}
	}
	live := &fakeReleases{tracklists: map[string]*musicbrainz.DiscoverEditionTracklist{
		ct.EditionID(70): newer(70, 1), ct.EditionID(71): newer(71, 2), ct.EditionID(80): newer(80, 8),
	}, editions: []musicbrainz.DiscoverEdition{newer(80, 8).DiscoverEdition}}
	f := newCatalogFixture(t, CatalogOptions{MetadataIndex: index, Releases: &metadataindex.ReleaseReader{Index: index, Live: live}})
	get := func(group int, edition string, status int) (page releasePage) {
		t.Helper()
		if edition != "" {
			edition = "?edition=" + edition
		}
		w := f.send(f.account, "discover/releases/"+ct.GroupID(group)+edition, nil)
		if w.Code != status || status == 200 && json.Unmarshal(w.Body.Bytes(), &page) != nil {
			t.Fatalf("group %d%s: HTTP %d, want %d: %s", group, edition, w.Code, status, w.Body)
		}
		return page
	}

	act := ct.Credited("Act")[0].(ct.Object)["artist"].(ct.Object)["id"].(string)
	line := func(disc, position, n int, number string) string {
		return fmt.Sprintf(`{"disc":%d,"position":%d,"number":"%s","kind":"track","title":"Song %d","artist":"Act","recordingMbid":"%s","durationMs":%d}`, disc, position, number, n, ct.RecordingID(n), 1000*n)
	}
	about := `{"releaseMbid":"` + ct.EditionID(1) + `","date":"2026-08-10","country":"XW","formats":["Digital Media","CD"],"disambiguation":"","discCount":2,"trackCount":3`
	want := `{"releaseGroupMbid":"` + ct.GroupID(1) + `","title":"Lantern","artist":"Act","artistCredits":[{"mbid":"` + act + `","name":"Act"}],"releaseType":"EP","releaseDate":"2025-12-01",` +
		`"edition":` + about + `,"coverArtUrl":"https://coverartarchive.org/release/` + ct.EditionID(1) + `/front-250"},"editions":[` + about + `},` +
		`{"releaseMbid":"` + ct.EditionID(2) + `","date":"2026-09-22","country":"KR","formats":["CD"],"disambiguation":"","discCount":1,"trackCount":1}],"editionsTruncated":false,` +
		`"tracks":[` + line(1, 1, 1, "1") + `,` + line(1, 2, 2, "2") + `,` + line(2, 1, 1, "B1") + `]}`
	if w := f.send(f.account, "discover/releases/"+ct.GroupID(1), nil); w.Code != 200 || strings.TrimSpace(w.Body.String()) != want {
		t.Fatalf("HTTP %d\n%s\nwant\n%s", w.Code, w.Body, want)
	}
	if page := get(1, ct.EditionID(2), 200); page.Edition.ReleaseMBID != ct.EditionID(2) || len(page.Tracks) != 1 || len(page.Editions) != 2 {
		t.Fatalf("another edition: %+v", page)
	}
	// MusicBrainz merged these into the group and the edition above.
	if page := get(90, "", 200); page.ReleaseGroupMBID != ct.GroupID(1) || page.Tracks[0].RecordingMBID != song {
		t.Fatalf("a retired group: %+v", page)
	}
	if page := get(1, ct.EditionID(90), 200); page.Edition.ReleaseMBID != ct.EditionID(2) {
		t.Fatalf("a retired edition: %+v", page.Edition)
	}
	get(1, ct.EditionID(3), 404) // in the file, under another group
	get(3, "", 404)              // no edition has a disc
	if page := f.music(f.account, "q=lantern&kind=album", 200); len(page.Results) != 3 || page.Results[0].ReleaseType == "" {
		t.Fatalf("search rows without their type: %+v", page.Results)
	}
	if len(live.listed)+len(live.opened) != 0 {
		t.Fatalf("asked MusicBrainz for %v and %v", live.listed, live.opened)
	}

	asked := func(listed, opened string) {
		t.Helper()
		if strings.Join(live.listed, " ") != listed || strings.Join(live.opened, " ") != opened {
			t.Fatalf("asked MusicBrainz for %v and %v, want %q and %q", live.listed, live.opened, listed, opened)
		}
		live.listed, live.opened = nil, nil
	}
	if page := get(1, ct.EditionID(70), 200); page.Edition.ReleaseMBID != ct.EditionID(70) || len(page.Editions) != 2 {
		t.Fatalf("an edition newer than the file: %+v", page)
	}
	asked("", ct.EditionID(70))
	get(1, ct.EditionID(71), 404)
	asked("", ct.EditionID(71))
	if page := get(8, "", 200); page.Edition.ReleaseMBID != ct.EditionID(80) {
		t.Fatalf("a group newer than the file: %+v", page)
	}
	asked(ct.GroupID(8), ct.EditionID(80))

	if err := os.Chmod(path, 0600); err != nil {
		t.Fatal(err)
	}
	raw, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	defer raw.Close()
	if _, err := raw.Exec(`UPDATE tracklist SET row=x'00'`); err != nil {
		t.Fatal(err)
	}
	damaged, err := metadataindex.Open(t.Context(), path)
	if err != nil {
		t.Fatal(err)
	}
	defer damaged.Close()
	f.router.catalog.Releases = &metadataindex.ReleaseReader{Index: damaged, Live: live}
	get(1, "", 503) // MusicBrainz can't read it either: an outage, not an empty album
	asked("", ct.EditionID(1))
	live.tracklists[ct.EditionID(1)] = newer(1, 1)
	get(1, "", 200)
	asked("", ct.EditionID(1))
}

// One cold page is exactly two provider requests, and the second follows the first.
func TestDiscoverReleaseUsesTwoProviderRequests(t *testing.T) {
	group, release, song := uuid.NewString(), uuid.NewString(), uuid.NewString()
	about := `"release-group":{"id":"` + group + `","title":"Lantern","primary-type":"EP","first-release-date":"2026"},"artist-credit":[{"artist":{"id":"` + uuid.NewString() + `","name":"Act"}}]`
	var paths []string
	client := musicbrainz.NewClientWithTransport(nil, discoveryCatalogTransport(func(r *http.Request) (*http.Response, error) {
		paths = append(paths, r.URL.Path)
		body := `{"release-count":1,"release-offset":0,"releases":[{"id":"` + release + `","title":"Lantern","date":"2026-08-10","status":"Official","media":[{"format":"CD"}],` + about + `}]}`
		if strings.HasSuffix(r.URL.Path, release) {
			body = `{"id":"` + release + `","title":"Lantern","media":[{"position":1,"format":"CD","track-count":1,"track-offset":0,"tracks":[{"id":"` + uuid.NewString() + `","position":1,"number":"1","title":"Low Tide","recording":{"id":"` + song + `"}}]}],` + about + `}`
		}
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(body))}, nil
	}))
	f := newCatalogFixture(t, CatalogOptions{Releases: client})
	w := f.send(f.account, "discover/releases/"+group, nil)
	var page releasePage
	if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &page) != nil || page.ReleaseType != "EP" || page.Artist != "Act" || len(page.Tracks) != 1 || page.Tracks[0].RecordingMBID != song {
		t.Fatalf("HTTP %d %s", w.Code, w.Body)
	}
	if !slices.Equal(paths, []string{"/ws/2/release", "/ws/2/release/" + release}) {
		t.Fatalf("asked for %v", paths)
	}
}
