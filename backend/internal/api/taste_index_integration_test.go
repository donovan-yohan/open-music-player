package api

import (
	"bytes"
	"errors"
	"fmt"
	"path/filepath"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
	"github.com/openmusicplayer/backend/internal/discovery"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/taste"
)

func tasteIndex(t *testing.T, when time.Time, records ...catalog.Record) *metadataindex.Index {
	t.Helper()
	seq := int64(when.Sub(time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)) / time.Hour)
	path := filepath.Join(t.TempDir(), "metadata.sqlite")
	feed := catalogtest.Feed(0, seq, records...)
	if _, err := metadataindex.Build(t.Context(), path, bytes.NewReader(feed)); err != nil {
		t.Fatal(err)
	}
	idx, err := metadataindex.Open(t.Context(), path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { idx.Close() })
	return idx
}

func TestTasteIndexPrivatePicks(t *testing.T) {
	f, provider := onlineFixture(t)
	now := time.Now().UTC()
	artist := catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, Title: "Fixture Artist", MBID: uuid.NewString()}}
	known := catalogSong(artist.MBID, "Here")
	old := catalogSong(artist.MBID, "Overlooked")
	old.ReleaseDate = "2010-03-01"
	fresh := catalogSong(artist.MBID, "Just out")
	fresh.ReleaseDate = now.AddDate(0, 0, -2).Format(time.DateOnly)
	future := catalogSong(artist.MBID, "Not yet")
	future.ReleaseDate = now.AddDate(0, 0, 2).Format(time.DateOnly)
	idx := tasteIndex(t, now, artist, known, old, fresh, future)
	f.router.catalog.MetadataIndex = idx
	p := profileOf(t, f, f.account, `{"revision":"none","songs":[{"artist":"fixture artist","title":"Here","weight":88}]}`)
	page := picksOf(t, f, f.account)
	if page.Status != "ready" || page.Source != "index" || page.IndexAsOf == nil || !page.IndexAsOf.Equal(idx.Info().AsOf) || page.Revision != p.Revision {
		t.Fatalf("expected private index picks, got %s/%s", page.Source, page.Status)
	}
	if len(page.Songs) != 1 || page.Songs[0].MBID != old.MBID || len(page.Releases) != 1 || page.Releases[0].MBID != fresh.MBID {
		t.Fatal(page)
	}
	if len(page.IndexRefs) != 2 {
		t.Fatal("expected only the two visible recordings to have references")
	}
	for _, row := range append(page.Songs, page.Releases...) {
		record, err := idx.SourceRecord(t.Context(), catalog.Song, row.MBID, page.IndexRefs[row.MBID])
		if err != nil || record.MBID != row.MBID || row.IndexRef != "" {
			t.Fatal("invalid selection or changed legacy entry shape", err)
		}
		if row.CanSave || row.SourceID != "" || row.TrackID != 0 || row.Reason == "" {
			t.Fatal(row)
		}
	}
	if other := picksOf(t, f, f.other); other.Status != "no_profile" || other.IndexAsOf != nil {
		t.Fatal(other)
	}
	f.count(`user_library WHERE user_id=$1`, 0, f.account)
	f.owned(old)
	if page = picksOf(t, f, f.account); len(page.Songs) != 0 || len(page.Releases) != 1 || len(page.IndexRefs) != 1 || page.IndexRefs[fresh.MBID] == "" {
		t.Fatal(page)
	}
	f.mustExec(`INSERT INTO weekly_profiles(user_id,state) VALUES($1,$2)`, f.account, `{"Feedback":{"`+fresh.MBID+`":{"vote":"down"}}}`)
	if page = picksOf(t, f, f.account); page.Status != "no_catalog" || page.IndexAsOf != nil {
		t.Fatal(page)
	}
	f.mustExec(`UPDATE weekly_profiles SET state=$2 WHERE user_id=$1`, f.account, `{"Artists":{"`+artist.MBID+`":{"blocked":true}}}`)
	if page = picksOf(t, f, f.account); page.Status != "no_catalog" || page.IndexAsOf != nil {
		t.Fatal(page)
	}
	if after := profileOf(t, f, f.account, nil); after.Revision != p.Revision || after.Online != 0 || !after.CanMatch || len(provider.matches)+provider.feeds != 0 {
		t.Fatal("reading the index changed consent or contacted a provider")
	}
	f.count(`release_radar_daily WHERE user_id=$1`, 0, f.account)
}

func TestTasteIndexLooksPastMissingCredits(t *testing.T) {
	f, provider := onlineFixture(t)
	artist := catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, Title: "Hélice", MBID: uuid.NewString()}}
	other := catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, Title: "Another", MBID: uuid.NewString()}}
	old := catalogSong(artist.MBID, "Overlooked")
	old.Artist = artist.Title
	joint := catalogSong(artist.MBID, "Not a solo")
	joint.Artist, joint.ArtistMBIDs = artist.Title, []string{artist.MBID, other.MBID}
	mismatch := catalogSong(artist.MBID, "Another spelling")
	mismatch.Artist = "Helice"
	var songs []taste.Song
	for n := range 32 {
		songs = append(songs, taste.Song{Artist: fmt.Sprintf("Unknown %d", n), Title: "Once", Weight: 90})
	}
	songs = append(songs, taste.Song{Artist: "HE\u0301LICE", Title: "Known", Weight: 60})
	profileOf(t, f, f.account, map[string]any{"revision": "none", "songs": songs})
	now := time.Now().UTC()
	f.router.catalog.MetadataIndex = tasteIndex(t, now, artist, other, joint, old, mismatch)
	if page := picksOf(t, f, f.account); len(page.Songs) != 1 || page.Songs[0].MBID != old.MBID {
		t.Fatalf("missed a unique artist or accepted a conflicting credit: %+v", page)
	}
	for _, name := range []string{"Hélice", "Helice"} {
		other.Title = name
		f.router.catalog.MetadataIndex = tasteIndex(t, now, artist, other, old)
		if page := picksOf(t, f, f.account); page.Status != "no_catalog" || len(provider.matches)+provider.feeds != 0 {
			t.Fatal(page)
		}
	}
}

func TestTasteIndexAgeAndReadFailures(t *testing.T) {
	f, provider := onlineFixture(t)
	profileOf(t, f, f.account, tasteReview)
	now := time.Now().UTC()
	artist := catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, Title: "Wave", MBID: uuid.NewString()}}
	old, recent := catalogSong(artist.MBID, "Other"), catalogSong(artist.MBID, "New")
	old.Artist, recent.Artist = artist.Title, artist.Title
	old.ReleaseDate = "2001-04-01"
	recent.ReleaseDate = now.AddDate(0, 0, -15).Format(time.DateOnly)
	stale := tasteIndex(t, now.AddDate(0, 0, -7), artist, recent, old)
	f.router.catalog.MetadataIndex = stale
	page := picksOf(t, f, f.account)
	if page.IndexAsOf == nil || !page.IndexAsOf.Equal(stale.Info().AsOf) || len(page.Releases) != 0 || len(page.Songs) != 1 || page.Songs[0].MBID != old.MBID {
		t.Fatal(page)
	}
	f.router.catalog.MetadataIndex = tasteIndex(t, now.AddDate(0, 0, -7), artist, recent)
	if page = picksOf(t, f, f.account); page.Status != "no_catalog" || page.IndexAsOf != nil {
		t.Fatal(page)
	}
	f.router.catalog.MetadataIndex = tasteIndex(t, now.Add(2*time.Hour), artist, old)
	tasteRequest(t, f, f.account, picksPath, nil, 503)
	if err := stale.Close(); err != nil {
		t.Fatal(err)
	}
	f.router.catalog.MetadataIndex = stale
	tasteRequest(t, f, f.account, picksPath, nil, 503)
	if len(provider.matches)+provider.feeds != 0 {
		t.Fatal("index failure sent a provider request")
	}
	f.count(`release_radar_daily WHERE user_id=$1`, 0, f.account)
}

func TestTasteIndexRespectsRevisionConsentAndPublication(t *testing.T) {
	f, provider := onlineFixture(t)
	artist := catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, Title: "Wave", MBID: uuid.NewString()}}
	song := catalogSong(artist.MBID, "Local")
	song.Artist = artist.Title
	idx := tasteIndex(t, time.Now().UTC(), artist, song)
	f.router.catalog.MetadataIndex = idx
	p := profileOf(t, f, f.account, tasteReview)
	read := func() taste.Profile {
		t.Helper()
		current, err := f.repo.Taste(t.Context(), f.account)
		if err != nil {
			t.Fatal(err)
		}
		return current
	}
	refuse := func(stale taste.Profile) {
		t.Helper()
		_, err := discovery.IndexTastePicks(t.Context(), f.repo, idx, f.account, stale, time.Now().UTC())
		if !errors.Is(err, catalog.ErrChanged) {
			t.Fatalf("stale selection was not rejected: %v", err)
		}
	}
	before := read()
	on := matchTaste(t, f, p.Revision, true)
	refuse(before)
	if page := picksOf(t, f, f.account); page.Source != "musicbrainz" || page.IndexAsOf != nil {
		t.Fatal(page)
	}
	off := matchTaste(t, f, on.Revision, false)
	if page := picksOf(t, f, f.account); page.Source != "index" || page.Revision != off.Revision || page.IndexAsOf == nil || len(page.Songs) != 1 || page.Songs[0].MBID != song.MBID {
		t.Fatal(page)
	}
	before = read()
	f.importRows(0, 1, catalogSong(uuid.NewString(), "Unrelated"))
	refuse(before)
	if page := picksOf(t, f, f.account); page.Source != "catalog" || page.Status != "empty" || page.IndexAsOf != nil || provider.feeds != 2 {
		t.Fatal(page)
	}
}
