package api

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"slices"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/musicbrainz"
)

func TestACutReleaseListKeepsTheAlbum(t *testing.T) {
	f := newAddFixture(t)
	link := f.upload("PickedByMe1", 147, nil)
	var releases []any
	for i := range 25 {
		title := fmt.Sprintf("Hits %d", i)
		releases = append(releases, map[string]any{
			"id": uuid.NewString(), "title": title, "status": "Official", "date": fmt.Sprintf("%d-01-01", 1970+i), "country": "DE",
			"release-group": map[string]any{"id": uuid.NewString(), "title": title, "primary-type": "Album", "secondary-types": []string{"Compilation"}},
			"artist-credit": []any{map[string]any{"name": "Various Artists", "artist": map[string]any{"id": "89ad4ac3-39f7-470e-963a-56509c546377", "name": "Various Artists"}}},
			"media": []any{map[string]any{"position": 1, "format": "CD", "track-count": 20, "track-offset": 16, "tracks": []any{
				map[string]any{"id": uuid.NewString(), "position": 17, "number": "17", "title": "Pop Off Pop Off", "length": 141285}}}},
		})
	}
	body, err := json.Marshal(map[string]any{
		"id": popOff, "title": "Pop Off Pop Off", "length": 141285, "video": false, "disambiguation": "", "relations": []any{}, "releases": releases,
		"artist-credit": []any{map[string]any{"name": "KiiiKiii", "joinphrase": "", "artist": map[string]any{"id": "bdbc7927-6ff5-4a64-a2dd-9756323008e1", "name": "KiiiKiii"}}},
	})
	if err != nil {
		t.Fatal(err)
	}
	f.add.Music = musicbrainz.NewClientWithTransport(nil, addTransport(func(r *http.Request) (*http.Response, error) {
		return &http.Response{StatusCode: http.StatusOK, Header: http.Header{}, Body: io.NopCloser(bytes.NewReader(body)), Request: r}, nil
	}))
	f.run()
	job := f.request(f.account, map[string]any{"url": link, "indexRef": f.index("Pop Off Pop Off")}, http.StatusCreated)
	if !slices.Contains(job.Missing, "trackPosition") {
		t.Errorf("missing = %v", job.Missing)
	}
	f.wait(f.account, job.JobID)
	wantFields(t, f.song(f.account), map[string]any{
		"title": "Pop Off Pop Off", "album": "WhyKiiiKiii", "cover_art_url": albumCover, "release_group_mbid": whyKiiiKiii, "release_mbid": nil, "track_number": nil,
	})
}

func TestAddKeepsTheListenersOwnEdits(t *testing.T) {
	f := newAddFixture(t)
	link := f.upload("PickedByMe1", 147, nil)
	f.run()
	var plain CreateDownloadResponse
	if err := json.Unmarshal(f.send(f.account, "downloads", map[string]any{"url": link}).Body.Bytes(), &plain); err != nil {
		t.Fatal(err)
	}
	track := f.wait(f.account, plain.JobID)
	if w := f.put(f.account, fmt.Sprintf("tracks/%d/metadata-override", track), `{"title":"My Title","artist":null,"album":"My Album"}`); w.Code != http.StatusOK {
		t.Fatalf("edit = %d %s", w.Code, w.Body)
	}
	f.wait(f.account, f.request(f.account, map[string]any{"url": link}, http.StatusCreated).JobID)
	// What they typed stays. What they left alone is now the song's.
	wantFields(t, f.song(f.account), map[string]any{
		"title": "My Title", "artist": "KiiiKiii", "album": "My Album", "track_number": 3, "recording_mbid": popOff, "has_metadata_override": true,
	})
	if w := f.put(f.account, fmt.Sprintf("tracks/%d/metadata-override", track), `{"title":null,"artist":null,"album":null}`); w.Code != http.StatusOK {
		t.Fatalf("reset = %d %s", w.Code, w.Body)
	}
	wantFields(t, f.song(f.account), savedPopOff)
}
