package taste

import (
	"fmt"
	"slices"
	"testing"
	"time"

	"github.com/openmusicplayer/backend/internal/catalog"
)

func TestForYouGivesOtherArtistsRoomBeforeRepeats(t *testing.T) {
	var seeds []catalog.Seed
	var hits []catalog.Hit
	for i, artist := range []string{"First", "Second", "Third", "Fourth"} {
		credit := []string{artist}
		seeds = append(seeds, catalog.Seed{Record: catalog.Record{Identity: catalog.Identity{ArtistMBIDs: credit}}})
		for j := range 24 {
			id := catalog.Identity{Kind: catalog.Song, MBID: fmt.Sprintf("%s-%d", artist, j), ArtistMBIDs: credit, Artist: artist, Title: fmt.Sprint(j)}
			hits = append(hits, catalog.Hit{Record: catalog.Record{Identity: id, Weight: 1000 - 30*i - j}, Entry: catalog.Entry{Identity: id}})
		}
	}
	slices.Reverse(hits)
	got := (Index{}).Rank("rev", "catalog", time.Now(), seeds, hits)
	if len(got.Songs) != 20 {
		t.Fatalf("got %d songs", len(got.Songs))
	}
	for n, song := range got.Songs {
		if song.Artist != seeds[n%4].ArtistMBIDs[0] || song.Title != fmt.Sprint(n/4) {
			t.Fatalf("position %d: got %s %s", n, song.Artist, song.Title)
		}
	}
}

func TestReleaseRadarChoosesNewestDaysBeforeLimiting(t *testing.T) {
	now := time.Date(2026, 9, 15, 0, 0, 0, 0, time.UTC)
	artist := []string{"d3cd0c83-12f7-4a98-b3fb-9f66cfb341aa"}
	seeds := []catalog.Seed{{Record: catalog.Record{Identity: catalog.Identity{ArtistMBIDs: artist}}}}
	var hits []catalog.Hit
	for age := -1; age <= 25; age++ {
		i := catalog.Identity{Kind: catalog.Song, MBID: fmt.Sprintf("8251e2a1-3978-4197-8a26-%012d", age+1),
			ArtistMBIDs: artist, Artist: "Group", Title: fmt.Sprint(age), ReleaseDate: now.AddDate(0, 0, -age).Format(time.DateOnly)}
		hits = append(hits, catalog.Hit{Record: catalog.Record{Identity: i, Weight: age + 2}, Entry: catalog.Entry{Identity: i}})
	}
	got := (Index{}).Rank("rev", "catalog", now, seeds, hits)
	if len(got.Releases) != 20 || len(got.Songs) != 0 {
		t.Fatalf("wrong shelves: %+v", got)
	}
	for age, e := range got.Releases {
		if e.Title != fmt.Sprint(age) {
			t.Fatalf("expected age %d, got %s", age, e.Title)
		}
	}
}
