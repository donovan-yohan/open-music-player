package discovery

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"path/filepath"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
	"github.com/openmusicplayer/backend/internal/radartest"
)

func radarSnapshot(t *testing.T, when time.Time) *metadataindex.Index {
	t.Helper()
	var records []catalog.Record
	for i := 0; i < 25; i++ {
		credit := []string{radarArtist.String()}
		date := "2026-11-12"
		switch i {
		case 0:
			credit = []string{"eeeeeeee-1111-4111-8111-111111111111"}
		case 1:
			date = "2026-12-10"
		case 2:
			date = "2026-11"
		case 3:
			credit = append([]string{"eeeeeeee-1111-4111-8111-111111111111"}, credit...)
		}
		records = append(records, catalog.Record{Identity: catalog.Identity{Kind: catalog.Song,
			MBID: fmt.Sprintf("%08d-2222-4222-8222-222222222222", i), Title: "Local", Artist: "Named",
			ArtistMBIDs: credit, ReleaseDate: date}})
	}
	seq := int64(when.Sub(time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)) / time.Hour)
	path := filepath.Join(t.TempDir(), "snapshot.sqlite")
	if _, err := metadataindex.Build(t.Context(), path, bytes.NewReader(catalogtest.Feed(0, seq, records...))); err != nil {
		t.Fatal(err)
	}
	index, err := metadataindex.Open(t.Context(), path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { index.Close() })
	return index
}

func TestRadarIndexFailureReadbackAndRecovery(t *testing.T) {
	ctx := t.Context()
	f := &dailyCatalog{fail: true, owned: map[uuid.UUID]map[uuid.UUID]bool{}}
	original, clock := dailyService(t, f)
	index := radarSnapshot(t, radarNow)
	s := original.WithMetadataIndex(index)
	user := radartest.RadarAccount(t, s.daily.database)
	read := func() (RadarPage, error) { return s.ReadWithOrdering(ctx, user, clock.now(), RadarVarietyPolicy) }
	p, err := read()
	if err != nil || p.IndexAsOf == nil || !p.IndexAsOf.Equal(radarNow) || len(p.Items) != 20 || p.Coverage.ProviderStatus != "unavailable" ||
		!p.Coverage.Partial || !containsRadar(p.Coverage.Reasons, "provider_unavailable") || p.Coverage.DateRejected != 1 || p.Coverage.Retrieved != 23 ||
		p.Items[0].RecordingMbid != "00000003-2222-4222-8222-222222222222" {
		t.Fatalf("cold fallback: %v %+v", err, p)
	}
	var failed bool
	if err := s.daily.database.QueryRowContext(ctx, `SELECT phase='failed' AND candidates IS NULL AND token=provider_failure_token FROM release_radar_daily WHERE user_id=$1`, user).Scan(&failed); err != nil || !failed {
		t.Fatalf("index masqueraded as daily success: %t %v", failed, err)
	}
	before := dailyRowIdentity(t, s, user)
	if _, err := s.Read(ctx, user, clock.now()); !errors.Is(err, errRadarDailyUnavailable) {
		t.Fatal("legacy request must not claim a fresh provider page", err)
	}
	s = NewDailyRadarService(f, f, f, s.daily.database).WithMetadataIndex(index)
	s.daily.now = clock.now
	f.owned[user] = make(map[uuid.UUID]bool)
	for _, item := range p.Items {
		f.owned[user][uuid.MustParse(item.RecordingMbid)] = true
	}
	p, err = read()
	if err != nil || len(p.Items) != 2 || *p.Coverage.OwnedExcluded != 20 || f.count() != 1 {
		t.Fatalf("restart must recheck all local candidates, not reissue: %+v %v", p, err)
	}
	f.membershipFail = true
	if _, err := read(); !errors.Is(err, errRadarDailyUnavailable) {
		t.Fatal("unknown membership", err)
	}
	f.membershipFail = false
	for _, item := range p.Items {
		f.owned[user][uuid.MustParse(item.RecordingMbid)] = true
	}
	if _, err := read(); !errors.Is(err, errRadarDailyUnavailable) {
		t.Fatal("no available local songs is not a successful provider answer", err)
	}
	delete(f.owned, user)
	if p, err := read(); err != nil || len(p.Items) != 20 || dailyRowIdentity(t, s, user) != before || f.count() != 1 {
		t.Fatal("read changed the provider receipt or failed to restore removed items", err)
	}
	clock.advance(24 * time.Hour)
	f.fail = false
	p, err = read()
	if err != nil || p.IndexAsOf != nil || len(p.Items) != 0 || p.Coverage.ProviderStatus != "ok" || f.count() != 2 {
		t.Fatal("a valid upstream empty must win", err, p)
	}
	var ready bool
	if err := s.daily.database.QueryRowContext(ctx, `SELECT phase='ready' AND provider_failure_token IS NULL FROM release_radar_daily WHERE user_id=$1`, user).Scan(&ready); err != nil || !ready {
		t.Fatalf("stale failure marker survived: %t %v", ready, err)
	}
}

func TestRadarIndexRequiresProvenFailureAndFreshSnapshot(t *testing.T) {
	ctx := t.Context()
	f := &dailyCatalog{seedFail: true}
	s, clock := dailyService(t, f)
	index := radarSnapshot(t, radarNow)
	s = s.WithMetadataIndex(index)
	u := radartest.RadarAccount(t, s.daily.database)
	unavailable := func(service *RadarService) {
		t.Helper()
		p, err := service.ReadWithOrdering(ctx, u, clock.now(), RadarVarietyPolicy)
		if !errors.Is(err, errRadarDailyUnavailable) || len(p.Items) != 0 {
			t.Fatal("unproven downtime, stale index or wrong claim", err, p)
		}
	}
	unavailable(s)
	f.seedFail, f.fail = false, true
	unavailable(s)
	if f.count() != 0 {
		t.Fatal("seed failure triggered a retry")
	}
	clock.advance(24 * time.Hour)
	unavailable(s.WithMetadataIndex(radarSnapshot(t, clock.now().Add(-7*24*time.Hour))))
	unavailable(s.WithMetadataIndex(radarSnapshot(t, clock.now().Add(time.Hour))))
	if p, err := s.ReadWithOrdering(ctx, u, clock.now(), RadarVarietyPolicy); err != nil || len(p.Items) == 0 || f.count() != 1 {
		t.Fatal("fresh public file did not recover a failed claim locally", err)
	}
	if _, err := s.daily.database.ExecContext(ctx, `UPDATE release_radar_daily SET token=$2 WHERE user_id=$1`, u, uuid.New()); err != nil {
		t.Fatal(err)
	}
	unavailable(s)
	if f.count() != 1 {
		t.Fatal("spent a second refresh after a claim changed")
	}
}

type radarSecondFailure struct{ dailyCatalog }

func (f *radarSecondFailure) SearchTracks(ctx context.Context, q string, limit, offset int, skip bool) (*musicbrainz.SearchResponse[musicbrainz.TrackResult], error) {
	f.fail = offset > 0
	return f.dailyCatalog.SearchTracks(ctx, q, limit, offset, skip)
}

func TestRadarIndexNeverMixesAnUnfinishedProviderPage(t *testing.T) {
	f := &radarSecondFailure{dailyCatalog{rows: dailyRows(101)}}
	s, clock := dailyService(t, &f.dailyCatalog)
	s.catalog = f
	s = s.WithMetadataIndex(radarSnapshot(t, radarNow))
	u := radartest.RadarAccount(t, s.daily.database)
	p, err := s.ReadWithOrdering(t.Context(), u, clock.now(), RadarVarietyPolicy)
	if err != nil || len(p.Items) != 20 || p.Coverage.Retrieved != 23 || f.count() != 2 {
		t.Fatalf("second page outage: %v, %+v", err, p)
	}
	for _, item := range p.Items {
		if item.Title != "Local" {
			t.Fatal("partial primary result escaped", item)
		}
	}
}
