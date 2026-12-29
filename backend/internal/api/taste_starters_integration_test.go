package api

import (
	"context"
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/storage"
)

const startersPath = "me/discovery/starters"

type starterProbe func(string) (*storage.ObjectInfo, error)

func (probe starterProbe) StatObject(_ context.Context, key string) (*storage.ObjectInfo, error) {
	return probe(key)
}

func TestTasteStartersWithoutAPublication(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	seed := newRadioSeed(t, f.db, t.Context())
	library := db.NewLibraryRepository(f.db)
	f.router.radioHandlers = NewRadioHandlers(library, starterProbe(func(key string) (*storage.ObjectInfo, error) {
		switch key {
		case "owned/rain", "owned/drift":
			return &storage.ObjectInfo{Size: 25}, nil
		case "owned/missing":
			return &storage.ObjectInfo{Size: 0}, nil
		default:
			t.Errorf("ineligible audio probed: %s", key)
			return nil, nil
		}
	}))
	read := func(user uuid.UUID, ids ...int64) {
		t.Helper()
		raw := tasteRequest(t, f, user, startersPath, nil, 200)
		var reply struct {
			Tracks []struct {
				ID            int64
				Title, Artist string
			}
		}
		if err := json.Unmarshal(raw, &reply); err != nil || reply.Tracks == nil || strings.Contains(string(raw), "owned/") || strings.Contains(string(raw), "weight") {
			t.Fatalf("invalid starter response: %s", raw)
		}
		var got []int64
		for _, track := range reply.Tracks {
			if track.Title == "" || track.Artist == "" {
				t.Fatalf("missing display metadata: %s", raw)
			}
			got = append(got, track.ID)
		}
		if !slices.Equal(got, ids) {
			t.Fatalf("got %s, want %v", raw, ids)
		}
	}
	rain := seed(f.account, "Rain", "Leaves", "owned/rain", 160000, 0)
	drift := seed(f.account, "Drift", "Tide", "owned/drift", 150000, 0)
	seed(f.account, "Missing", "Tide", "owned/missing", 161000, 0)
	seed(f.account, "Unrelated", "Canal", "owned/unrelated", 180000, 0)
	seed(f.other, "Rain", "Leaves", "foreign/rain", 160000, 0)
	muted := seed(f.account, "Rain", "Leaves", "owned/muted", 150000, 0)
	blocked := seed(f.account, "Grey", "Leaves", "owned/blocked", 150000, 0)
	recording, artist := uuid.NewString(), uuid.NewString()
	f.mustExec(`UPDATE tracks SET mb_recording_id=$1 WHERE id=$2`, recording, muted)
	f.mustExec(`UPDATE tracks SET mb_artist_id=$1 WHERE id=$2`, artist, blocked)
	f.mustExec(`INSERT INTO weekly_profiles(user_id,state) VALUES($1,$2)`, f.account, `{"Feedback":{"`+recording+`":{"vote":"down"}},"Artists":{"`+artist+`":{"blocked":true}}}`)
	read(f.account)
	tasteRequest(t, f, f.account, startersPath+"?user="+f.other.String(), nil, 400)
	p := profileOf(t, f, f.account, `{"revision":"none","songs":[{"artist":"Leaves","title":"Rain","weight":92},{"artist":"Tide","title":"Missing","weight":60}]}`)
	read(f.account, rain, drift)
	read(f.other)
	// A stronger match outside the first probe-sized prefix wins. A recently
	// added, unrelated song cannot displace it by consuming a probe.
	want := []int64{rain, drift}
	for i := range 36 {
		id := seed(f.account, fmt.Sprintf("Wave %d", i), "Tide", "owned/drift", 160000, 0)
		if i < 8 {
			want = append(want, id)
		}
	}
	read(f.account, want...)
	profileOf(t, f, f.account, map[string]any{"revision": p.Revision, "remove": true})
	read(f.account)
	empty := profileOf(t, f, f.account, nil)
	profileOf(t, f, f.account, fmt.Sprintf(`{"revision":%q,"songs":[{"artist":"Leaves","title":"Rain","weight":1}]}`, empty.Revision))
	read(f.account, rain)
	f.count("playlist_tracks", 0)
	f.count("play_events", 0)
	f.count("download_jobs", 0)
}

func TestTasteStartersRecheckMembershipAndImportAfterAudio(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	id := newRadioSeed(t, f.db, t.Context())(f.account, "Rain", "Leaves", "owned/rain", 160000, 0)
	p := profileOf(t, f, f.account, `{"revision":"none","songs":[{"artist":"Leaves","title":"Rain","weight":72}]}`)
	for _, removeProfile := range []bool{false, true} {
		entered := make(chan struct{})
		resume := make(chan struct{})
		f.router.radioHandlers = NewRadioHandlers(db.NewLibraryRepository(f.db), starterProbe(func(string) (*storage.ObjectInfo, error) {
			close(entered)
			select {
			case <-resume:
			case <-t.Context().Done():
			}
			return &storage.ObjectInfo{Size: 10}, nil
		}))
		done := make(chan string, 1)
		go func() {
			w := f.send(f.account, startersPath, nil)
			done <- fmt.Sprintf("%d %s", w.Code, w.Body.String())
		}()
		select {
		case <-entered:
		case got := <-done:
			t.Fatalf("request ended before audio: %s", got)
		}
		if removeProfile {
			profileOf(t, f, f.account, map[string]any{"revision": p.Revision, "remove": true})
		} else {
			f.mustExec(`DELETE FROM user_library WHERE user_id=$1 AND track_id=$2`, f.account, id)
			f.mustExec(`INSERT INTO user_library(user_id,track_id) VALUES ($1,$2)`, f.account, id)
		}
		close(resume)
		if got := <-done; !strings.HasPrefix(got, `200 {"tracks":[]}`) {
			t.Fatalf("stale read %s", got)
		}
	}
}
