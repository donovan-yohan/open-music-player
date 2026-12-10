package api

import (
	"encoding/json"
	"net/http/httptest"
	"testing"
)

func TestMalformedLibraryTrackFilterRefusesBeforeRead(t *testing.T) {
	for _, q := range []string{"track_id=", "track_id=0", "track_id=-1", "track_id=x", "track_id=2&track_id=3", "track_id=%ZZ", "track_id=1&track_id=%ZZ", "track_id=12;invalid"} {
		rec := httptest.NewRecorder()
		(&LibraryHandlers{}).GetLibrary(rec, playlistRequest(playlistOwner(), "GET", "/api/v1/library?"+q, "", nil))
		var body LibraryErrorResponse
		if json.Unmarshal(rec.Body.Bytes(), &body) != nil || rec.Code != 400 || body.Code != "INVALID_TRACK_ID" {
			t.Errorf("%s: %d", q, rec.Code)
		}
	}
}
func TestLibraryTrackFilterDoesNotReplaceAuthOrOtherFilters(t *testing.T) {
	rec := httptest.NewRecorder()
	(&LibraryHandlers{}).GetLibrary(rec, httptest.NewRequest("GET", "/api/v1/library?track_id=%ZZ", nil))
	if rec.Code != 401 {
		t.Fatalf("malformed query bypassed auth: %d", rec.Code)
	}
	for _, query := range []string{"sort=invalid", "track_id=1&sort=invalid"} {
		rec = httptest.NewRecorder()
		(&LibraryHandlers{}).GetLibrary(rec, playlistRequest(playlistOwner(), "GET", "/api/v1/library?"+query, "", nil))
		var body LibraryErrorResponse
		if json.Unmarshal(rec.Body.Bytes(), &body) != nil || rec.Code != 400 || body.Code != "INVALID_SORT" {
			t.Fatalf("%s did not pass track filter validation: %d %s", query, rec.Code, body.Code)
		}
	}
}
