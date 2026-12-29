package discovery

import (
	"context"
	"errors"
	"strings"
	"time"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
)

// PublicSearch belongs only to explicit, public metadata reads. Matching,
// personal enrichment and exact source resolution keep the original client.
type PublicSearch struct {
	primary MusicCatalog
	index   *metadataindex.Index
}

func NewPublicSearch(primary MusicCatalog, index *metadataindex.Index) *PublicSearch {
	if primary == nil {
		return nil
	}
	return &PublicSearch{primary: primary, index: index}
}

func (s *PublicSearch) eligible(text string, offset int, skip bool) bool {
	if s.index == nil || skip || offset != 0 || strings.ContainsAny(text, `:"{}[]()~^*?\|!`) {
		return false
	}
	// The older direct search API also accepts provider-specific expressions.
	// Never silently weaken a filter, negation or phrase into a bag of words.
	for _, word := range strings.Fields(text) {
		if word == "OR" || word == "AND" || word == "NOT" || strings.HasPrefix(word, "-") || strings.HasPrefix(word, "+") {
			return false
		}
	}
	return true
}

func (s *PublicSearch) SearchArtists(ctx context.Context, q string, limit, offset int, skip bool) (*musicbrainz.SearchResponse[musicbrainz.ArtistResult], error) {
	if live, ok := s.primary.(interactiveMusicCatalog); ok && s.eligible(q, offset, skip) {
		return publicPage(musicbrainz.WithPriorSearchMatches(ctx), s.index, catalog.Artist, q, q, limit, offset, live.SearchInteractiveArtists, indexedArtist)
	}
	return s.primary.SearchArtists(ctx, q, limit, offset, skip)
}

func (s *PublicSearch) SearchAlbums(ctx context.Context, q string, limit, offset int, skip bool) (*musicbrainz.SearchResponse[musicbrainz.AlbumResult], error) {
	if live, ok := s.primary.(interactiveMusicCatalog); ok && s.eligible(q, offset, skip) {
		return publicPage(musicbrainz.WithPriorSearchMatches(ctx), s.index, catalog.Album, q, q, limit, offset, live.SearchInteractiveAlbums, indexedAlbum)
	}
	return s.primary.SearchAlbums(ctx, q, limit, offset, skip)
}

type interactiveTrackCatalog interface {
	SearchInteractiveTracks(context.Context, string, int, int) (*musicbrainz.SearchResponse[musicbrainz.TrackResult], error)
}

func (s *PublicSearch) SearchTracks(ctx context.Context, q string, limit, offset int, skip bool) (*musicbrainz.SearchResponse[musicbrainz.TrackResult], error) {
	if live, ok := s.primary.(interactiveTrackCatalog); ok && s.eligible(q, offset, skip) {
		return publicPage(musicbrainz.WithPriorSearchMatches(ctx), s.index, catalog.Song, q, q, limit, offset, live.SearchInteractiveTracks, indexedTrack)
	}
	return s.primary.SearchTracks(ctx, q, limit, offset, skip)
}

func providerFailed(err error) bool {
	return err != nil && !errors.Is(err, context.Canceled) && !errors.Is(err, musicbrainz.ErrNotFound) &&
		!errors.Is(err, musicbrainz.ErrSearchRejected) && !errors.Is(err, musicbrainz.ErrInvalidDiscoverBrowse)
}

// Reserve part of the caller's budget for a local read. Provider cancellation
// must not cancel that read, but caller cancellation must stop both.
func primaryContext(ctx context.Context, budget, reserve time.Duration) (context.Context, context.CancelFunc) {
	if deadline, ok := ctx.Deadline(); ok {
		budget = min(budget, time.Until(deadline))
	}
	return context.WithTimeout(ctx, budget-min(reserve, budget/4))
}

// WithPublicIndex preserves healthy and empty provider pages, and existing
// eligible same-query cached pages. An offset from the provider must never
// continue into a differently ordered local result set.
func WithPublicIndex[T any](ctx context.Context, index *metadataindex.Index, offset int, timeout time.Duration,
	primary func(context.Context) (*T, error), offline func(context.Context, *metadataindex.Index) (*T, error),
) (*T, error) {
	if index == nil || offset != 0 {
		return primary(ctx)
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	const reserve = 750 * time.Millisecond
	upstream, cancel := primaryContext(ctx, timeout, reserve)
	page, err := primary(upstream)
	cancel()
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if !providerFailed(err) {
		return page, err
	}
	local, done := context.WithTimeout(ctx, reserve)
	defer done()
	result, localErr := offline(local, index)
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if localErr != nil || result == nil || local.Err() != nil {
		// A snapshot miss is not proof of a live empty result.
		return page, err
	}
	return result, nil
}

func publicPage[T any](ctx context.Context, index *metadataindex.Index, kind, text, query string, limit, offset int,
	live func(context.Context, string, int, int) (*musicbrainz.SearchResponse[T], error), convert func(catalog.Record) T,
) (*musicbrainz.SearchResponse[T], error) {
	limit = min(limit, 100)
	return WithPublicIndex(ctx, index, offset, catalogSearchTimeout, func(ctx context.Context) (*musicbrainz.SearchResponse[T], error) {
		return live(ctx, query, limit, offset)
	}, func(ctx context.Context, local *metadataindex.Index) (*musicbrainz.SearchResponse[T], error) {
		matches, err := local.Search(ctx, kind, text, limit, 0)
		if err != nil || len(matches.Rows) == 0 {
			return nil, err
		}
		stamp := local.Info().AsOf
		result := &musicbrainz.SearchResponse[T]{Limit: limit, Total: len(matches.Rows), Stale: true, IndexAsOf: &stamp, Truncated: matches.More}
		for _, row := range matches.Rows {
			result.Results = append(result.Results, convert(row))
		}
		return result, nil
	})
}

func firstArtist(r catalog.Record) string {
	if len(r.ArtistMBIDs) > 0 {
		return r.ArtistMBIDs[0]
	}
	return ""
}

func indexedArtist(r catalog.Record) musicbrainz.ArtistResult {
	return musicbrainz.ArtistResult{MBID: r.MBID, Name: r.Title, Disambiguation: r.Version}
}

func indexedAlbum(r catalog.Record) musicbrainz.AlbumResult {
	return musicbrainz.AlbumResult{MBID: r.MBID, Title: r.Title, Artist: r.Artist, ArtistMBID: firstArtist(r), ReleaseDate: r.ReleaseDate}
}

func indexedTrack(r catalog.Record) musicbrainz.TrackResult {
	// The snapshot carries a display credit and distinct artist IDs, not a
	// list of canonically named pairs. Don't fabricate empty artist names.
	return musicbrainz.TrackResult{MBID: r.MBID, Title: r.Title, Artist: r.Artist, ArtistMBID: firstArtist(r),
		Album: r.Album, AlbumMBID: r.AlbumMBID, ReleaseGroupMBID: r.AlbumMBID, FirstReleaseDate: r.ReleaseDate,
		Duration: r.DurationMS, ArtistCreditsTruncated: len(r.ArtistMBIDs) != 0}
}
