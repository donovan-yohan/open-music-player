package api

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/discovery"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
)

// Installed apps download what /source returns. An official SoundCloud upload
// looks like the best match, but yt-dlp refuses most of them.
func TestRecordingSourceSkipsProtectedUploads(t *testing.T) {
	const (
		protected = "https://soundcloud.com/kiiikiii-music/pop-off-pop-off"
		official  = `{"id":"2379175562","title":"Pop Off Pop Off","uploader":"KiiiKiii","duration":141.331,"webpage_url":"` + protected + `"}` + "\n"
		repost    = `{"id":"2","title":"KiiiKiii - Pop Off Pop Off","uploader":"someone","duration":141,"webpage_url":"https://soundcloud.com/someone/pop-off"}` + "\n"
		video     = `{"id":"aaaaaaaaaaa","title":"KiiiKiii - Pop Off Pop Off","uploader":"someone","duration":141,"url":"https://www.youtube.com/watch?v=aaaaaaaaaaa"}` + "\n"
	)
	link := func(resource string) string {
		return `{"type":"free streaming","type-id":"7e41ef12-a124-4324-afdb-fdbae687a89c","target-type":"url","direction":"forward","attributes":[],"url":{"resource":"` + resource + `"}}`
	}
	for _, tt := range []struct{ name, linked, youtube, soundcloud, want string }{
		{"only the protected upload", "", "", official, `null`},
		{"YouTube has it too", "", video, official, `"https://www.youtube.com/watch?v=aaaaaaaaaaa"`},
		{"the next SoundCloud match", "", "", official + repost, `"https://soundcloud.com/someone/pop-off"`},
		{"MusicBrainz links the protected upload", link(protected), video, "", `"https://www.youtube.com/watch?v=aaaaaaaaaaa"`},
		{"MusicBrainz links nothing else", link(protected), "", "", `null`},
		{"MusicBrainz links an open upload", link("https://soundcloud.com/someone/pop-off"), video, "", `"https://soundcloud.com/someone/pop-off"`},
	} {
		t.Run(tt.name, func(t *testing.T) {
			dir := t.TempDir()
			for name, body := range map[string]string{"youtube": tt.youtube, "soundcloud": tt.soundcloud, "yt-dlp": `#!/bin/sh
for last do :; done
case "$last" in
  ytsearch*) cat "${0%/*}/youtube" ;;
  scsearch*) cat "${0%/*}/soundcloud" ;;
  *music.youtube.com/search*) ;;
  ` + protected + `) echo null; echo 'ERROR: [soundcloud] 2379175562: This video is DRM protected' >&2; exit 1 ;;
  https://soundcloud.com/*) echo '{"id":"2","title":"x","webpage_url":"'"$last"'"}' ;;
  *) exit 1 ;;
esac
`} {
				if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0o700); err != nil {
					t.Fatal(err)
				}
			}
			t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
			body := `{"id":"` + sourceTestMBID + `","video":false,"title":"Pop Off Pop Off","length":141285,"artist-credit":[{"name":"KiiiKiii"}],"relations":[` + tt.linked + `]}`
			h := &BrowseHandlers{sources: discovery.NewDefaultService(), mbClient: musicbrainz.NewClientWithTransport(nil, catalogSourceTransport(func(*http.Request) (*http.Response, error) {
				return &http.Response{StatusCode: http.StatusOK, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(body))}, nil
			}))}
			r := httptest.NewRequest(http.MethodGet, sourceTestPath, nil)
			r.SetPathValue("mb_id", sourceTestMBID)
			r = r.WithContext(context.WithValue(r.Context(), auth.UserContextKey, &auth.UserContext{UserID: uuid.New()}))
			w := httptest.NewRecorder()
			h.GetRecordingSource(w, r)
			if want := `{"recordingMbid":"` + sourceTestMBID + `","sourceUrl":` + tt.want + "}\n"; w.Code != http.StatusOK || w.Body.String() != want {
				t.Fatalf("source = %d %s, want %s", w.Code, w.Body, want)
			}
		})
	}
}
