package api

import (
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
)

func TestCatalogRestoreUsesPersonalRejectionNotGrant(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	song := catalogSong(uuid.NewString(), "Hidden copy")
	song.SourceURLs = []string{"https://music.youtube.com/watch?v=ABCDEFGHIJK", "https://soundcloud.com/fixture/another"}
	f.importRows(0, 5, song)
	a := f.grant(song, true)
	route := "recordings/" + song.MBID + "/"
	type hidden struct{ SourceID, RejectionID, Label string }
	read := func(user uuid.UUID) ([]catalog.Source, []hidden) {
		var snapshot struct {
			Sources       []catalog.Source
			HiddenSources []hidden
		}
		f.request(user, route+"sources", nil, 200, &snapshot)
		if snapshot.HiddenSources == nil {
			t.Fatal("no undo state for this recording")
		}
		return snapshot.Sources, snapshot.HiddenSources
	}
	undo := func(h hidden) map[string]string {
		return map[string]string{"sourceId": h.SourceID, "rejectionId": h.RejectionID}
	}
	reject := func(id string) { f.request(f.account, route+"reject", map[string]string{"sourceId": id}, 200, nil) }
	visible, none := read(f.account)
	if len(visible) != 3 || len(none) != 0 {
		t.Fatal(visible, none)
	}
	_, _ = read(f.other)
	reject(visible[1].SourceID)
	reject(a.SourceID)
	reject(a.SourceID) // a replay is not another hide or another undo ticket
	song.Title = "Updated title"
	f.importRows(5, 6, song)
	left, hiddenNow := read(f.account)
	if len(left) != 1 || left[0].Provider != "soundcloud" || len(hiddenNow) != 2 {
		t.Fatal(left, hiddenNow)
	}
	rights, link := hiddenNow[0], hiddenNow[1]
	if rights.SourceID != a.SourceID || !catalog.ValidID(rights.RejectionID) || !strings.Contains(rights.Label, "Catalog") || link.SourceID != visible[1].SourceID || !strings.Contains(link.Label, "YouTube") || !strings.Contains(link.Label, "ABCDEFGHIJK") {
		t.Fatal(hiddenNow)
	}
	others, otherHidden := read(f.other)
	if len(others) != 3 || len(otherHidden) != 0 {
		t.Fatal("cross-account preferences", others, otherHidden)
	}
	f.request(f.account, route+"stream?sourceId="+a.SourceID, nil, 404, nil)
	f.request(f.other, route+"restore", undo(rights), 200, nil) // idempotent personal no-op
	f.request(f.account, route+"restore", map[string]string{"sourceId": a.SourceID, "rejectionId": link.RejectionID}, 409, nil)
	f.request(f.account, route+"restore", map[string]string{"sourceId": a.SourceID}, 400, nil)
	f.request(f.account, route+"restore", `{"sourceId":"`+a.SourceID+`","rejectionId":"`+rights.RejectionID+`","force":true}`, 400, nil)
	f.count("catalog_source_rejections", 2)
	for i := 0; i < 2; i++ {
		var got map[string]any
		f.request(f.account, route+"restore", undo(rights), 200, &got)
		if got["rejected"] != false || got["mbid"] != song.MBID || got["sourceId"] != a.SourceID || got["rejectionId"] != rights.RejectionID {
			t.Fatal(got)
		}
	}
	f.request(f.account, route+"stream?sourceId="+a.SourceID, nil, 200, nil)
	visible, still := read(f.account)
	if len(visible) != 2 || len(still) != 1 || still[0] != link {
		t.Fatal(visible, still)
	}
	reject(a.SourceID)
	f.request(f.account, route+"restore", undo(rights), 409, nil) // an older device cannot undo a later rejection
	_, newSet := read(f.account)
	if len(newSet) != 2 || newSet[0].RejectionID == rights.RejectionID {
		t.Fatal(newSet)
	}
	f.mustExec(`UPDATE catalog_grants SET revoked_at=now() WHERE source_id=$1`, a.SourceID)
	f.request(f.account, route+"restore", undo(newSet[0]), 200, nil)
	f.request(f.account, route+"stream?sourceId="+a.SourceID, nil, 404, nil)
	f.request(f.account, route+"save", catalog.Save{SourceID: a.SourceID}, 404, nil)
	f.request(f.account, route+"restore", undo(link), 200, nil)
	visible, none = read(f.account)
	if len(visible) != 2 || len(none) != 0 {
		t.Fatal("restore revived revoked audio", visible, none)
	}
	f.count("catalog_source_rejections", 0)
	f.count("tracks", 0)
	f.count("user_library", 0)
	f.count("download_jobs", 0)
}
