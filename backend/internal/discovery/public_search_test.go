package discovery

import (
	"bytes"
	"context"
	"net/http"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/openmusicplayer/backend/internal/aiassist"
	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
)

type unavailableCatalog struct {
	fakeMusicCatalog
	emptyArtists bool
}

func (c unavailableCatalog) SearchInteractiveTracks(ctx context.Context, query string, limit, offset int) (*musicbrainz.SearchResponse[musicbrainz.TrackResult], error) {
	return c.SearchTracks(ctx, query, limit, offset, false)
}

func (c unavailableCatalog) SearchInteractiveArtists(ctx context.Context, query string, limit, offset int) (*musicbrainz.SearchResponse[musicbrainz.ArtistResult], error) {
	if c.emptyArtists {
		return &musicbrainz.SearchResponse[musicbrainz.ArtistResult]{Results: []musicbrainz.ArtistResult{}, Limit: limit}, nil
	}
	return c.SearchArtists(ctx, query, limit, offset, false)
}

func (c unavailableCatalog) SearchInteractiveAlbums(ctx context.Context, query string, limit, offset int) (*musicbrainz.SearchResponse[musicbrainz.AlbumResult], error) {
	return c.SearchAlbums(ctx, query, limit, offset, false)
}

func TestGroupedSearchPreservesOutageAndLiveEmpty(t *testing.T) {
	file := filepath.Join(t.TempDir(), "index.sqlite")
	feed := catalogtest.Feed(0, 1,
		catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, MBID: "a1000000-0000-4000-8000-000000000001", Title: "Storm"}},
		catalog.Record{Identity: catalog.Identity{Kind: catalog.Album, MBID: "a1000000-0000-4000-8000-000000000002", Title: "Storm"}},
		catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: "a1000000-0000-4000-8000-000000000003", Title: "Storm"}})
	if _, err := metadataindex.Build(t.Context(), file, bytes.NewReader(feed)); err != nil {
		t.Fatal(err)
	}
	index, err := metadataindex.Open(t.Context(), file)
	if err != nil {
		t.Fatal(err)
	}
	defer index.Close()
	busy := musicbrainz.ErrCatalogBusy
	for _, tc := range []struct {
		name     string
		empty    bool
		affected []string
	}{
		{"outage", false, []string{"tracks", "artists", "albums"}},
		{"empty artists", true, []string{"tracks", "albums"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			provider := unavailableCatalog{fakeMusicCatalog{tracksErr: busy, artistsErr: busy, albumsErr: busy}, tc.empty}
			service := NewService(ServiceConfig{MusicCatalog: provider, MetadataIndex: index})
			page := service.Search(t.Context(), "Storm", []string{CatalogProvider}, 8)
			if len(page.Providers) != 1 || len(page.Results) != 0 || len(page.Sections) != len(tc.affected) {
				t.Fatalf("unexpected results: %+v", page)
			}
			for i, section := range page.Sections {
				if section.Kind != tc.affected[i] || len(section.Items) != 1 || section.Items[0].IndexAsOf == nil || !section.Items[0].IndexAsOf.Equal(index.Info().AsOf) {
					t.Fatalf("unexpected section or missing date: %+v", section)
				}
			}
			summary := page.Providers[0]
			if summary.Provider != CatalogProvider || summary.Status != ProviderStatusFailed || summary.ResultCount != len(tc.affected) || summary.Error == nil || !slices.Equal(summary.Error.FailedSections, tc.affected) {
				t.Fatalf("recovery misreported: %+v", summary)
			}
			verified := searchVerification(&aiassist.Intent{}, "Storm", page.Providers, nil)
			if !slices.Contains(verified.Unverified, "provider:"+CatalogProvider) {
				t.Fatal("assist claimed successful provider grounding")
			}
		})
	}
}

func TestAgentCatalogDoesNotInheritPublicRecovery(t *testing.T) {
	index := radarSnapshot(t, time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC))
	provider := unavailableCatalog{fakeMusicCatalog: fakeMusicCatalog{tracksErr: musicbrainz.ErrCatalogBusy}}
	service := NewService(ServiceConfig{MusicCatalog: provider, MetadataIndex: index})
	page := service.Search(t.Context(), "Local", []string{CatalogProvider}, 8)
	if len(page.Sections) == 0 || page.Sections[0].Kind != "tracks" || len(page.Sections[0].Items) == 0 || page.Sections[0].Items[0].IndexAsOf == nil {
		t.Fatal("expected a public snapshot match")
	}
	handler := newAgentToolsTestHandler(t, service, "", time.Now, 2, time.Second)
	response := callTool(t, handler, "/search-catalog", issueCapability(t, handler), `{"query":"Local","kind":"track"}`, http.StatusBadGateway)
	if got := toolErrorCode(t, response); got != "CATALOG_UNAVAILABLE" {
		t.Fatalf("unexpected private failure: %q", got)
	}
}
