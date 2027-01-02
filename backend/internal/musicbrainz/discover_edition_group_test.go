package musicbrainz

import (
	"encoding/json"
	"net/http"
	"strings"
	"testing"

	"github.com/google/uuid"
)

// A release page gets the group's name, type and credit from the editions it
// already reads. The older edition routes keep their exact shape.
func TestEditionsDescribeTheirGroup(t *testing.T) {
	isolateFixtureBudgets(t)
	calls := 0
	client := NewClientWithTransport(fixturePublicCache(t), fixtureTransport(func(r *http.Request) (*http.Response, error) {
		calls++
		if r.URL.Path != "/ws/2/release" || !strings.Contains(r.URL.Query().Get("inc"), "release-groups") {
			t.Errorf("unexpected request %s", r.URL)
		}
		return fixtureResponse(200, `{"release-count":4,"release-offset":0,"releases":[
 {"id":"`+musicSong+`","title":"Harbour (Deluxe)","media":[{"format":"CD","track-count":6},{"format":"CD","track-count":2}],"release-group":{"id":"`+discoverBrowseGroup+`","title":"Harbour","primary-type":"EP","first-release-date":"2026-08-10",`+discoverBrowseCredit+`}},
 {"id":"`+musicOther+`","title":"Harbour","media":[],"release-group":{"id":"`+discoverBrowseGroup+`","title":"Harbour","primary-type":null}},
 {"id":"`+discoverBrowseArtist+`","title":"Harbour","media":[{"format":"CD","track-count":6},{"format":"DVD"}],"release-group":{"id":"`+discoverBrowseGroup+`"}},
 {"id":"`+discoverBrowseGroup+`","title":"Harbour","media":[{"format":"CD","track-count":-1}],"release-group":{"id":"`+discoverBrowseGroup+`"}}]}`), nil
	}))
	var page *DiscoverBrowsePage[DiscoverEdition]
	var err error
	for range 2 { // the second answer comes from the cache and must be as complete
		page, err = client.BrowseReleaseGroupEditions(t.Context(), uuid.MustParse(discoverBrowseGroup), 25, 0)
	}
	if err != nil || len(page.Results) != 4 || calls != 1 {
		t.Fatalf("%+v, %v after %d requests", page, err, calls)
	}
	group := page.Results[0].Group
	if group.Title != "Harbour" || group.ReleaseType != "EP" || group.FirstReleaseDate != "2026-08-10" || group.Artist != "Credited Alias & Selected artist" || len(group.ArtistCredits) != 2 {
		t.Fatalf("group: %+v", group)
	}
	if unknown := page.Results[1].Group; unknown.ReleaseType != "" || unknown.Artist != "" {
		t.Fatalf("made up what the provider left out: %+v", unknown)
	}
	if n := page.Results[0].ListedTracks; n == nil || *n != 8 {
		t.Fatalf("two discs of 6 and 2 tracks: %v", n)
	}
	for i, why := range map[int]string{1: "no media", 2: "a disc without a count", 3: "an impossible count"} {
		if n := page.Results[i].ListedTracks; n != nil {
			t.Errorf("%s: claimed %d tracks", why, *n)
		}
	}
	wire, err := json.Marshal(page)
	if err != nil || strings.Contains(string(wire), `"Group"`) || strings.Contains(string(wire), `EP`) || strings.Contains(strings.ToLower(string(wire)), "tracks") || strings.Contains(string(wire), "trackCount") {
		t.Fatalf("the edition list changed: %s, %v", wire, err)
	}
}
