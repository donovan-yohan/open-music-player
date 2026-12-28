package api

import (
	"context"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
)

func TestCatalogCrossArtistNeighbors(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	seed, first, second, noAudio := catalogSong(uuid.NewString(), "Origin"), catalogSong(uuid.NewString(), "First"), catalogSong(uuid.NewString(), "Second"), catalogSong(uuid.NewString(), "No file")
	second.Weight = 999
	f.importRows(0, 1, seed, first, second, noAudio)
	pl := f.playlist(f.owned(seed))
	f.grant(first, true)
	f.grant(second, false)
	find := func(in any, want ...string) {
		t.Helper()
		var out catalog.Page
		f.request(f.account, "recommendations", in, 200, &out)
		if len(out.Results) != len(want) {
			t.Fatalf("expected %v, got %+v", want, out)
		}
		for i, item := range out.Results {
			if item.MBID != want[i] || item.Reason != "Similar to Origin" {
				t.Fatalf("bad recommendation: %+v", item)
			}
		}
	}
	radio := catalog.Recommendation{Mode: "radio", SeedMBID: seed.MBID}
	find(radio)
	graph := catalog.RecordingNeighbors{MBID: seed.MBID, RetrievedAt: time.Now().UTC().Add(-time.Minute), Related: []string{noAudio.MBID, first.MBID, second.MBID}}
	for range 2 {
		if err := f.repo.StoreNeighbors(context.Background(), graph); err != nil {
			t.Fatal(err)
		}
	}
	for _, bad := range []catalog.RecordingNeighbors{
		{MBID: seed.MBID, RetrievedAt: graph.RetrievedAt.Add(-time.Minute), Related: []string{second.MBID}},
		{MBID: seed.MBID, RetrievedAt: graph.RetrievedAt, Related: []string{second.MBID}},
		{MBID: seed.MBID, RetrievedAt: graph.RetrievedAt.Add(time.Hour), Related: []string{second.MBID}},
		{MBID: seed.MBID, RetrievedAt: time.Now(), Related: []string{seed.MBID}},
		{MBID: uuid.NewString(), RetrievedAt: time.Now(), Related: []string{first.MBID}},
	} {
		if err := f.repo.StoreNeighbors(context.Background(), bad); err == nil {
			t.Fatal("conflicting or invalid graph accepted")
		}
	}
	find(radio, first.MBID, second.MBID)
	find(catalog.Recommendation{Mode: "playlist", PlaylistID: pl}, first.MBID)
	f.mustExec(`UPDATE catalog_neighbors SET algorithm='unrecognized'`)
	find(radio)
	f.mustExec(`UPDATE catalog_neighbors SET algorithm=$1,retrieved_at=now()-interval '31 days'`, catalog.RecordingAlgorithm)
	find(radio)
	f.count("user_library", 1)
	f.count("playlist_tracks", 1)
	f.importRows(1, 2, catalog.Record{Identity: catalog.Identity{MBID: seed.MBID, Kind: catalog.Song}, Deleted: true})
	f.count("catalog_neighbors", 0)
}
