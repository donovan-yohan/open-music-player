package api

import (
	"context"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/discovery"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
	"github.com/openmusicplayer/backend/internal/weekly"
)

type presetWeeklyStore struct {
	*weeklyExportStore
	checks int
}

func (s *presetWeeklyStore) Eligibility(context.Context, uuid.UUID, []string, time.Time) (weekly.Eligibility, error) {
	s.checks++
	// The second recording entered the library between generation and serve.
	return weekly.Eligibility{Owned: map[string]bool{weeklyRecordingB: s.checks > 1}}, nil
}

type presetProvider struct{}

func (presetProvider) SearchTracks(context.Context, string, int, int, bool) (*musicbrainz.SearchResponse[musicbrainz.TrackResult], error) {
	credits := []musicbrainz.ArtistCredit{{MBID: weeklyArtistA}}
	return &musicbrainz.SearchResponse[musicbrainz.TrackResult]{Total: 2, Results: []musicbrainz.TrackResult{
		{MBID: weeklyRecordingA, Artist: "Artist", Title: "Song", Duration: 123456, ArtistCredits: credits},
		{MBID: weeklyRecordingB, Artist: "Artist", Title: "Owned", Duration: 234567, ArtistCredits: credits},
	}}, nil
}

func TestPresetWarmWeeklyPublicationOnly(t *testing.T) {
	state := weekly.NewState()
	state.Artists[weeklyArtistA] = weekly.Artist{Interested: true}
	store := &presetWeeklyStore{weeklyExportStore: &weeklyExportStore{state: state}}
	h := NewWeeklyHandlers(store, presetProvider{})
	now := time.Date(2026, 11, 14, 12, 0, 0, 0, time.UTC)
	h.now = func() time.Time { return now }
	user := uuid.New()
	calls := 0
	h.WarmPreset.Enqueue = func(ctx context.Context, owner uuid.UUID, kind string, songs []catalog.Record) {
		calls++
		if _, ok := ctx.Deadline(); !ok || user != owner || kind != "weekly" || len(songs) != 1 || songs[0].Kind != catalog.Song || songs[0].MBID != weeklyRecordingA || songs[0].Artist != "Artist" || songs[0].DurationMS != 123456 {
			t.Fatalf("wrong weekly %s %s %+v", owner, kind, songs)
		}
		if len(songs[0].ArtistMBIDs) != 1 || songs[0].ArtistMBIDs[0] != weeklyArtistA {
			t.Fatal("lost the weekly recording credit before admission")
		}
	}
	request := func(actor uuid.UUID, status int) string {
		r := httptest.NewRequest("GET", "/api/v1/me/discovery/weekly", nil)
		r = r.WithContext(context.WithValue(r.Context(), auth.UserContextKey, &auth.UserContext{UserID: actor}))
		w := httptest.NewRecorder()
		h.Weekly(w, r)
		if w.Code != status || strings.Contains(w.Body.String(), ":123456") || strings.Contains(w.Body.String(), "JustPublished") {
			t.Fatal(w.Code, w.Body.String())
		}
		return w.Body.String()
	}
	request(uuid.Nil, 401)
	request(user, 200)
	if calls != 0 {
		t.Fatal("warmed without consent")
	}
	store.state.Permissions["externalCatalogQueries"] = weekly.PermissionState{Enabled: true}
	first := request(user, 200)
	if calls != 1 || !strings.Contains(first, weeklyRecordingA) || strings.Contains(first, weeklyRecordingB) {
		t.Fatal(calls, first)
	}
	request(user, 200)
	if calls != 1 {
		t.Fatal("replayed weekly batch warmed again")
	}
	now = now.AddDate(0, 0, 7)
	request(user, 200)
	if calls != 2 {
		t.Fatal("missed next week's publication")
	}
}

func TestPresetWarmReleaseLocalDuration(t *testing.T) {
	user := uuid.New()
	calls, lookup := 0, 0
	p := PresetWarm{
		Record: func(ctx context.Context, kind, id string) (catalog.Record, error) {
			lookup++
			if _, ok := ctx.Deadline(); !ok || kind != catalog.Song {
				t.Fatal("unbounded or non-song lookup")
			}
			switch id {
			case weeklyRecordingA:
				return catalog.Record{Identity: catalog.Identity{MBID: id, Kind: kind, DurationMS: 123456}, SourceURLs: []string{"private"}}, nil
			case weeklyRecordingB:
				return catalog.Record{Identity: catalog.Identity{MBID: weeklyRecordingA, Kind: kind, DurationMS: 999}}, nil
			default:
				return catalog.Record{}, catalog.ErrNotFound
			}
		},
		Enqueue: func(ctx context.Context, owner uuid.UUID, kind string, songs []catalog.Record) {
			calls++
			if owner != user || kind != "release" || len(songs) != 1 || songs[0].MBID != weeklyRecordingA || songs[0].Artist != "Artist" || songs[0].DurationMS != 123456 || len(songs[0].SourceURLs) != 0 {
				t.Fatalf("wrong release %s %s %+v", owner, kind, songs)
			}
		},
	}
	items := []discovery.RadarSong{}
	for _, id := range []string{weeklyRecordingA, weeklyRecordingB, weeklyRecordingC} {
		items = append(items, discovery.RadarSong{RecordingMbid: id, Artist: "Artist", Title: "Song", ReleaseGroupMbid: weeklyArtistA})
	}
	p.release(context.Background(), user, items)
	canceled, stop := context.WithCancel(context.Background())
	stop()
	p.release(canceled, user, items)
	if calls != 1 || lookup != 3 {
		t.Fatal(calls, lookup)
	}
}
