package api

import (
	"net/http/httptest"
	"testing"
)

func TestMalformedLibraryTrackFilterRefusesBeforeRead(t *testing.T) {
	for _, q := range []string{"track_id=", "track_id=0", "track_id=-1", "track_id=x", "track_id=2&track_id=3"} {
		rec := httptest.NewRecorder()
		(&LibraryHandlers{}).GetLibrary(rec, playlistRequest(playlistOwner(), "GET", "/api/v1/library?"+q, "", nil))
		if rec.Code != 400 {
			t.Errorf("%s: %d", q, rec.Code)
		}
	}
}
