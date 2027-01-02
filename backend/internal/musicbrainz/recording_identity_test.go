package musicbrainz

import (
	"bytes"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"testing"

	"github.com/google/uuid"
)

const (
	popOffRecording = "04894c82-6127-463c-85d2-e3ef9965c513"
	whyGroup        = "6555cfde-b3c4-45f9-9c9c-3e7dffe3eff6"
	whyDigital      = "2025d2a5-4cc6-4f17-aedf-39a8823cb398"
)

// identityClient answers with responses recorded from MusicBrainz.
func identityClient(status int) *Client {
	return NewClientWithTransport(nil, fixtureTransport(func(r *http.Request) (*http.Response, error) {
		file := map[string]string{"recording": "recording-pop-off-pop-off.json", "release": "release-whykiiikiii.json"}[filepath.Base(filepath.Dir(r.URL.Path))]
		body, err := os.ReadFile(filepath.Join("testdata", file))
		return &http.Response{StatusCode: status, Header: http.Header{}, Body: io.NopCloser(bytes.NewReader(body)), Request: r}, err
	}))
}

func TestRecordingIdentity(t *testing.T) {
	client := identityClient(http.StatusOK)
	id := uuid.MustParse(popOffRecording)
	got, err := client.GetRecordingIdentity(t.Context(), id)
	if err != nil {
		t.Fatal(err)
	}
	if got.Title != "Pop Off Pop Off" || got.Credit != "KiiiKiii" || got.ArtistMBID != "bdbc7927-6ff5-4a64-a2dd-9756323008e1" || got.LengthMs != 141285 || !got.Audio || got.URL != nil || len(got.Releases) < 3 {
		t.Fatalf("identity = %+v", got)
	}
	// The edition its release page opens, not the Korean one that prints 키키.
	release := got.DefaultRelease("")
	if release == nil || release.ReleaseMBID != whyDigital || release.ReleaseGroupMBID != whyGroup || release.Title != "WhyKiiiKiii" || release.Disc != 1 || release.Track != 3 {
		t.Fatalf("default release = %+v", release)
	}
	if cover := client.CoverURL(*release); cover != "https://coverartarchive.org/release-group/"+whyGroup+"/front-250" {
		t.Errorf("cover = %s", cover)
	}

	onEdition, err := client.GetEditionRecording(t.Context(), uuid.MustParse(whyDigital), id)
	if err != nil {
		t.Fatal(err)
	}
	placed := onEdition.Releases[0]
	if onEdition.Title != got.Title || onEdition.Credit != got.Credit || onEdition.LengthMs != got.LengthMs || !onEdition.Audio || placed.Disc != 1 || placed.Track != 3 || placed.ReleaseGroupMBID != whyGroup {
		t.Fatalf("on the edition = %+v", onEdition)
	}
	if cover := client.CoverURL(placed); cover != "https://coverartarchive.org/release/"+whyDigital+"/front-250" {
		t.Errorf("edition cover = %s", cover)
	}
	if _, err := client.GetEditionRecording(t.Context(), uuid.MustParse(whyDigital), uuid.New()); !errors.Is(err, ErrNotOnEdition) {
		t.Errorf("a recording the edition lacks: %v", err)
	}
	if _, err := identityClient(http.StatusServiceUnavailable).GetRecordingIdentity(t.Context(), id); !errors.Is(err, ErrCatalogBusy) {
		t.Errorf("busy = %v", err)
	}
}

func TestDefaultRelease(t *testing.T) {
	release := func(id, group, kind, date string, compilation bool) RecordingRelease {
		return RecordingRelease{DiscoverEdition: DiscoverEdition{ReleaseMBID: id, ReleaseGroupMBID: group, Status: "Official", Date: date, DiscCount: 1}, PrimaryType: kind, Compilation: compilation}
	}
	bootleg := release("bootleg", "g-boot", "Album", "1999-01-01", false)
	bootleg.Status = "Bootleg"
	song := RecordingIdentity{Releases: []RecordingRelease{
		bootleg,
		release("hits", "g-hits", "Album", "2001-01-01", true),
		release("single", "g-single", "Single", "2002-01-01", false),
		release("album-late", "g-album", "Album", "2004-01-01", false),
		release("album", "g-album", "Album", "2003-01-01", false),
	}}
	for group, want := range map[string]string{"": "album", "g-album": "album", "g-single": "single", "g-hits": "hits"} {
		if got := song.DefaultRelease(group); got == nil || got.ReleaseMBID != want {
			t.Errorf("DefaultRelease(%q) = %+v, want %s", group, got, want)
		}
	}
	if got := song.DefaultRelease("another album"); got != nil {
		t.Errorf("the song moved to %+v", got)
	}
	if got := (&RecordingIdentity{}).DefaultRelease(""); got != nil {
		t.Errorf("a recording on no release got %+v", got)
	}
}
