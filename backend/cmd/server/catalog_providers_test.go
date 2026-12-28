package main

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"slices"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/discovery"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
)

func TestCatalogSourceComposition(t *testing.T) {
	id := uuid.New()
	row := catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: id.String(), Title: "The Test", Artist: "Credited Name", DurationMS: 120000}, Credits: []string{"Credited Name", "Other"}}
	linked := "https://music.youtube.com/watch?v=ABCDEFGHIJK"
	alternative := "https://soundcloud.com/another/recording"
	current := &musicbrainz.RecordingSource{Title: row.Title, Artists: row.Credits, LengthMs: row.DurationMS, Audio: true, URLs: []string{linked, "https://invalid.example/item"}}
	lookups, searches := 0, 0
	direct := func(ctx context.Context, asked uuid.UUID) (*musicbrainz.RecordingSource, error) {
		if asked != id {
			t.Error("not selected MBID")
		}
		lookups++
		if current == nil {
			return nil, errors.New("offline")
		}
		return current, nil
	}
	candidates := func(ctx context.Context, facts discovery.RecordingFacts) ([]discovery.RecordingMatch, bool) {
		searches++
		if facts.Title != row.Title || facts.LengthMs != row.DurationMS || !slices.Equal(facts.Artists, row.Credits) || facts.Version != "" {
			t.Fatal("changed recording evidence")
		}
		return []discovery.RecordingMatch{{URL: alternative, Title: "Original metadata", Uploader: "Source artist", DurationMs: 119500}, {URL: "https://example.org/other"}}, false
	}
	lookup := catalogLookup(direct, candidates)
	ctx := context.Background()
	if lookups != 0 || searches != 0 {
		t.Fatal("network during setup")
	}
	result, partial := lookup(ctx, row)
	if partial || len(result) != 2 || result[0].Match != "linked" || result[1].Match != "candidate" || result[1].CanSave || result[1].TrackID != 0 || result[1].UploadTitle != "Original metadata" || result[1].Uploader != "Source artist" || result[1].DurationMS != 119500 {
		t.Fatal(result, partial)
	}
	row.Version = "live"
	result, _ = lookup(ctx, row)
	if len(result) != 1 || searches != 1 {
		t.Fatal("guessed version")
	}
	row.Version = ""
	current.Version = "instrumental"
	result, _ = lookup(ctx, row)
	if len(result) != 1 || searches != 1 {
		t.Fatal("ignored current version")
	}
	current.Version = ""
	current.Artists = []string{"Changed Artist"}
	result, _ = lookup(ctx, row)
	if len(result) != 1 || searches != 1 {
		t.Fatal("guessed uploads after a credit change")
	}
	current.Audio = false
	result, _ = lookup(ctx, row)
	if len(result) != 0 || searches != 1 {
		t.Fatal("video as recording")
	}
	current = nil
	result, partial = lookup(ctx, row)
	if !partial || len(result) != 1 || result[0].Match != "candidate" || searches != 2 {
		t.Fatal("lost offline catalog evidence", result, partial)
	}
	stopped, cancel := context.WithCancel(ctx)
	cancel()
	n := lookups
	lookup(stopped, row)
	if lookups != n || searches != 2 {
		t.Fatal("network after cancellation")
	}
}

func TestCatalogOffersComposition(t *testing.T) {
	calls := 0
	fake := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("query") != "Test Artist Test Album" || r.URL.Path != "/api/v1/search" || r.Header.Get("Authorization") != "" {
			t.Error("wrong metadata request")
		}
		calls++
		fmt.Fprint(w, `[{"title":"Test Artist - Test Album 2021","size":237,"indexerId":1,"indexer":"Listing","categories":[{"id":3000}],"ignored":"not in response"}]`)
	}))
	defer fake.Close()
	values := map[string]string{}
	read := func(k string) string { return values[k] }
	if f, err := catalogOffers(read); f != nil || err != nil {
		t.Fatal("enabled by default")
	}
	values["PROWLARR_ENABLED"] = "true"
	if f, err := catalogOffers(read); f != nil || err == nil {
		t.Fatal("enabled with no configuration")
	}
	values["PROWLARR_URL"] = fake.URL
	values["PROWLARR_INDEXER_IDS"] = "1"
	values["PROWLARR_API_KEY"] = uuid.NewString()
	f, err := catalogOffers(read)
	if f == nil || err != nil || calls != 0 {
		t.Fatal("not a lazy integration")
	}
	rows, partial, err := f(context.Background(), "Test Artist", "Test Album")
	if err != nil || partial || len(rows) != 1 || rows[0].Indexer != "Listing" || rows[0].SizeBytes != 237 || calls != 1 {
		t.Fatal("offer projection mismatch", rows, partial, err)
	}
}
