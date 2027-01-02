package musicbrainz

import (
	"encoding/json"
	"fmt"
	"maps"
	"net/http"
	"reflect"
	"strings"
	"testing"

	"github.com/google/uuid"

	ct "github.com/openmusicplayer/backend/internal/catalog/catalogtest"
)

// A stored release must mean exactly what MusicBrainz's own reply means, so
// each group here is read both ways.
func TestStoredEditionsMatchLiveOnes(t *testing.T) {
	boxSet := ct.Edition(3, "1998-05", "DE")
	for n := 1; n <= 100; n++ {
		boxSet["media"] = append(boxSet["media"].([]any), ct.Disc(n, "CD", ct.Track(1, n, nil), ct.Track(2, n, ct.Object{"artist-credit": ct.Credited("Soloist", "Orchestra")})))
	}
	mixed := ct.Disc(1, "Enhanced CD", ct.Track(1, 1, ct.Object{"number": "A1"}), ct.Track(2, 1, ct.Object{"number": "A2", "title": "Song 1, again", "length": nil}),
		ct.Track(3, 2, ct.Object{"artist-credit": ct.Credited("Guest", "Act")}))
	mixed["pregap"] = ct.Track(0, 3, ct.Object{"title": "Hidden"})
	mixed["data-tracks"] = []any{ct.Track(4, 4, ct.Object{"title": "Video"})}
	deluxe := ct.Edition(2, "2026-02-14", "JP", ct.Disc(1, "CD", ct.Track(1, 1, nil)), ct.Disc(2, "", ct.Track(1, 5, nil)), ct.Disc(3, "CD"))
	deluxe["title"], deluxe["disambiguation"], deluxe["artist-credit"] = "Harbour (deluxe)", "deluxe", ct.Credited("Act", "Friends")
	crowd := ct.Credited(strings.Split(strings.Repeat("a b c d ", 10), " ")[:40]...)
	bare := ct.Edition(5, "", "", ct.Disc(1, "", ct.Track(1, 1, ct.Object{"artist-credit": crowd})))
	delete(bare, "status")
	groups := []ct.Object{
		ct.ReleaseGroup(1, "EP", ct.Edition(1, "2026-02-13", "XW", mixed), deluxe), ct.ReleaseGroup(3, "Album", boxSet),
		ct.ReleaseGroup(5, "Single", bare, ct.Edition(6, "2026", "")), ct.ReleaseGroup(7, "Mixtape"),
	}
	withFixtureClock(t, func(t *testing.T) {
		client := NewClientWithTransport(nil, fixtureTransport(func(r *http.Request) (*http.Response, error) {
			for _, g := range groups {
				about := maps.Clone(g)
				delete(about, "releases")
				var editions []ct.Object
				for _, e := range g["releases"].([]ct.Object) {
					e = maps.Clone(e)
					e["release-group"] = about
					editions = append(editions, e)
					if strings.HasSuffix(r.URL.Path, "/"+e["id"].(string)) {
						body, err := json.Marshal(e)
						return fixtureResponse(200, string(body)), err
					}
				}
				if r.URL.Query().Get("release-group") == g["id"] {
					body, err := json.Marshal(ct.Object{"release-count": len(editions), "release-offset": 0, "releases": append([]ct.Object{}, editions...)})
					return fixtureResponse(200, string(body)), err
				}
			}
			return nil, fmt.Errorf("unexpected request: %s", r.URL)
		}))
		for _, g := range groups {
			rows := ct.Exported(g)
			var about struct{ Group json.RawMessage }
			if err := json.Unmarshal([]byte(rows[0]), &about); err != nil {
				t.Fatal(err)
			}
			live, err := client.BrowseReleaseGroupEditions(t.Context(), uuid.MustParse(g["id"].(string)), DiscoverBrowseMaxLimit, 0)
			if err != nil {
				t.Fatal(err)
			}
			group, err := ReadStoredGroup(about.Group)
			if err != nil {
				t.Fatal(err)
			}
			stored, err := group.Editions()
			for i := range stored { // a live page can't know it
				stored[i].Group.UsualLength = 0
			}
			if err != nil || !reflect.DeepEqual(stored, live.Results) {
				t.Fatalf("%s: %v\n%+v\nlive\n%+v", g["id"], err, stored, live.Results)
			}
			for i, row := range rows[1:] {
				var edition struct{ Release json.RawMessage }
				if err := json.Unmarshal([]byte(row), &edition); err != nil {
					t.Fatal(err)
				}
				live, err := client.GetEditionTracklist(t.Context(), uuid.MustParse(stored[i].ReleaseMBID))
				if err != nil {
					t.Fatal(err)
				}
				for i := range live.Tracks {
					live.Tracks[i].TrackMBID = ""
				}
				if stored, err := group.Tracklist(edition.Release); err != nil || !reflect.DeepEqual(stored, live) {
					t.Fatalf("%s: %v\n%+v\nlive\n%+v", live.ReleaseMBID, err, stored, live)
				}
			}
		}
	})
}

func TestStoredTracklistsAreChecked(t *testing.T) {
	rows := ct.Exported(ct.ReleaseGroup(1, "EP", ct.Edition(1, "2026-02-13", "XW", ct.Disc(1, "CD", ct.Track(1, 1, nil), ct.Track(2, 2, nil)))))
	unwrap := func(row string) string { return row[strings.Index(row, ":")+1 : len(row)-1] }
	group, release := unwrap(rows[0]), unwrap(rows[1])
	read := func(group, release string) (*DiscoverEditionTracklist, error) {
		g, err := ReadStoredGroup([]byte(group))
		if err != nil {
			return nil, err
		}
		return g.Tracklist([]byte(release))
	}
	if list, err := read(group, release); err != nil || list.TrackCount != 2 {
		t.Fatalf("%+v, %v", list, err)
	}

	// Discs 2 and 4 are all MusicBrainz has of this one, and a box set can be
	// larger than a reply is allowed to be.
	box := ct.Edition(2, "1990", "DE", ct.Disc(2, "CD", ct.Track(1, 1, nil)), ct.Disc(4, "CD", ct.Track(1, 2, nil)))
	rows = ct.Exported(ct.ReleaseGroup(2, "Album", box))
	twoDiscs, release2 := unwrap(rows[0]), unwrap(rows[1])
	if list, err := read(twoDiscs, release2); err != nil || list.DiscCount != 2 || list.Tracks[0].DiscPosition != 2 || list.Tracks[1].DiscPosition != 4 {
		t.Fatalf("discs 2 and 4: %+v, %v", list, err)
	}
	for n := range 300 {
		tracks := make([]any, 15)
		for i := range tracks {
			tracks[i] = ct.Track(i+1, n*20+i, nil)
		}
		box["media"] = append(box["media"].([]any), ct.Disc(n+5, "CD", tracks...))
	}
	rows = ct.Exported(ct.ReleaseGroup(2, "Album", box))
	if list, err := read(unwrap(rows[0]), unwrap(rows[1])); err != nil || list.DiscCount != 302 || len(list.Tracks) != 4502 {
		t.Fatalf("a large box set: %v", err)
	}
	for name, edit := range map[string][2]string{
		"another edition":   {group, strings.ReplaceAll(release, ct.EditionID(1), ct.EditionID(2))},
		"a gap":             {group, strings.Replace(release, `"position":2`, `"position":3`, 1)},
		"a place twice":     {group, strings.Replace(release, `"position":2`, `"position":1`, 1)},
		"a disc twice":      {strings.Replace(twoDiscs, `"position":4`, `"position":2`, 1), release2},
		"a track too many":  {strings.Replace(group, `"track-count":2`, `"track-count":1`, 1), release},
		"no discs":          {group, `{"id":"` + ct.EditionID(1) + `","media":[]}`},
		"no recording":      {group, strings.Replace(release, ct.RecordingID(2), "", 1)},
		"not JSON":          {group, release[:len(release)-1]},
		"a group without":   {`{"id":"` + ct.GroupID(1) + `"}`, release},
		"a damaged edition": {strings.Replace(group, ct.EditionID(1), "x", 1), release},
	} {
		if list, err := read(edit[0], edit[1]); err == nil {
			t.Errorf("%s: read as %+v", name, list)
		}
	}
}
