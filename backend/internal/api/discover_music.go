package api

import (
	"cmp"
	"context"
	"errors"
	"net/http"
	"slices"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
	"github.com/openmusicplayer/backend/internal/textfold"
)

const (
	discoverMusicPattern = "GET /api/v1/discover/music"

	// A local answer takes milliseconds. MusicBrainz gets its own share: three
	// kinds are at least two paced seconds apart.
	localMusicBudget = 2 * time.Second
	liveMusicBudget  = 4 * time.Second
	musicBudget      = localMusicBudget + liveMusicBudget + 500*time.Millisecond
)

type musicResult struct {
	catalog.Identity
	Version        string `json:"version"`
	CoverGroupMBID string `json:"coverGroupMbid,omitempty"`
	TrackID        int64  `json:"trackId,omitempty"`
}

type musicPage struct {
	Source        string        `json:"source"`         // catalog, index or musicbrainz
	AsOf          *time.Time    `json:"asOf,omitempty"` // date of a local copy
	Match         string        `json:"match"`
	LiveAvailable bool          `json:"liveAvailable"`
	Partial       bool          `json:"partial"`
	HasMore       bool          `json:"hasMore"`
	Results       []musicResult `json:"results"`
}

func musicError(w http.ResponseWriter, err error) {
	if errors.Is(err, catalog.ErrInvalid) {
		writeLibraryError(w, 400, "INVALID_REQUEST", "invalid music search")
		return
	}
	writeLibraryError(w, 503, "MUSIC_UNAVAILABLE", "music search is unavailable")
}

func newMusicResult(item catalog.Identity, track int64) musicResult {
	r := musicResult{Identity: item, Version: item.Version, TrackID: track}
	switch item.Kind {
	case catalog.Song:
		r.CoverGroupMBID = item.AlbumMBID
	case catalog.Album:
		r.CoverGroupMBID = item.MBID
	}
	return r
}

// discoverMusic owns the lookup order, so a client asks once: the published
// catalog, else the mounted index, and MusicBrainz only for what neither has.
// Uploads are a different question and never appear here.
func (h *CatalogHandlers) discoverMusic(_ http.ResponseWriter, r *http.Request, user uuid.UUID) (any, error) {
	q, err := catalogQuery(r, "q", "kind", "artistMbid", "limit", "offset", "live")
	if err != nil {
		return nil, err
	}
	s, err := pageSearch(q, false)
	if err != nil {
		return nil, err
	}
	live := q.Get("live") == "1"
	if _, err := s.Query(); err != nil || q.Has("live") && (!live || s.Offset > 0) ||
		s.ArtistMBID != "" && s.Kind != catalog.Song && s.Kind != catalog.Album {
		return nil, catalog.ErrInvalid
	}
	if live {
		page, err := h.liveMusic(r.Context(), user, s)
		if err == nil {
			page.HasMore = false // the first page is all there is
			return page, nil
		}
	}
	page, err := h.localMusic(r.Context(), user, s)
	if err != nil && !errors.Is(err, errNoLocalMusic) {
		return nil, err
	}
	answered := err == nil
	if live {
		// What the listener already sees doesn't become an error.
		if !answered || len(page.Results) == 0 {
			return nil, catalog.ErrUnavailable
		}
		page.Partial = true
		return page, nil
	}
	if answered && page.Match != catalog.None {
		return page, nil
	}
	fresh, err := h.liveMusic(r.Context(), user, s)
	switch {
	case err == nil:
		fresh.Partial = fresh.Partial || !answered && h.MetadataIndex != nil
		return fresh, nil
	case !answered:
		return nil, err
	}
	page.Partial = h.LiveMusic != nil
	return page, nil
}

var errNoLocalMusic = errors.New("no local music metadata")

// localMusic may pass over a catalog that was never published. One that can't
// be read is an outage, not permission to answer from something older.
func (h *CatalogHandlers) localMusic(ctx context.Context, user uuid.UUID, s catalog.Search) (musicPage, error) {
	ctx, cancel := context.WithTimeout(ctx, localMusicBudget)
	defer cancel()
	page := musicPage{Source: "catalog", LiveAvailable: h.LiveMusic != nil, Results: []musicResult{}}
	published, err := h.Repository.Search(ctx, user, s, time.Now().In(h.Location))
	if err == nil {
		page.AsOf, page.Match, page.HasMore = &published.AsOf, published.Match, published.HasMore
		for _, e := range published.Results {
			page.Results = append(page.Results, newMusicResult(e.Identity, e.TrackID))
		}
		return page, nil
	}
	if !errors.Is(err, catalog.ErrUnpublished) {
		return musicPage{}, err
	}
	if h.MetadataIndex == nil {
		return musicPage{}, errNoLocalMusic
	}
	found, err := h.MetadataIndex.Music(ctx, s)
	if errors.Is(err, catalog.ErrInvalid) {
		return musicPage{}, err
	}
	if err != nil {
		return musicPage{}, errNoLocalMusic // MusicBrainz can still answer
	}
	asOf := h.MetadataIndex.Info().AsOf
	page.Source, page.AsOf, page.Match, page.HasMore = "index", &asOf, found.Match, found.More
	page.Results, err = h.musicResults(ctx, user, found.Rows)
	return page, err
}

// liveMusic fails only if MusicBrainz answered nothing at all. One kind is
// asked at a time: the shared pacer would queue them anyway, and after a busy
// reply the rest aren't sent.
func (h *CatalogHandlers) liveMusic(ctx context.Context, user uuid.UUID, s catalog.Search) (musicPage, error) {
	if h.LiveMusic == nil {
		return musicPage{}, catalog.ErrUnavailable
	}
	kinds := []string{s.Kind}
	if s.Kind == "" || s.Kind == "all" {
		kinds = []string{catalog.Song, catalog.Artist, catalog.Album}
	}
	upstream, cancel := context.WithTimeout(ctx, liveMusicBudget)
	defer cancel()
	var hits []catalog.Hit
	answered := 0
	for _, kind := range kinds {
		rows, err := h.LiveMusic(upstream, kind, s.Text, s.ArtistMBID)
		if err != nil {
			if upstream.Err() != nil || errors.Is(err, musicbrainz.ErrCatalogBusy) {
				break
			}
			continue
		}
		answered++
		for _, row := range rows {
			hits = append(hits, catalog.Hit{Record: row, Entry: catalog.Entry{Identity: row.Identity}})
		}
	}
	if answered == 0 {
		return musicPage{}, catalog.ErrUnavailable
	}
	key := textfold.Words(s.Text)
	if s.Text == "" {
		slices.SortStableFunc(hits, func(a, b catalog.Hit) int {
			return cmp.Or(cmp.Compare(b.Record.Weight, a.Record.Weight), cmp.Compare(b.Entry.ReleaseDate, a.Entry.ReleaseDate), cmp.Compare(a.Entry.MBID, b.Entry.MBID))
		})
	} else {
		key = cmp.Or(key, textfold.Fold(s.Text))
		catalog.Rank(hits, key)
	}
	ranked, match := catalog.Leading(hits, s.Kind, key)
	var rows []catalog.Record
	end := min(s.Offset+s.Limit, len(ranked))
	for _, h := range ranked[min(s.Offset, end):end] {
		rows = append(rows, h.Record)
	}
	page := musicPage{Source: "musicbrainz", Match: match, Partial: answered < len(kinds)}
	// Every page is cut from the same cached first pages. If one is missing
	// now and arrives later, the next page would be cut from another list.
	page.HasMore = end < len(ranked) && end <= catalog.MaxOffset && !page.Partial
	var err error
	page.Results, err = h.musicResults(ctx, user, rows)
	return page, err
}

func (h *CatalogHandlers) musicResults(ctx context.Context, user uuid.UUID, rows []catalog.Record) ([]musicResult, error) {
	var songs []string
	for _, row := range rows {
		if row.Kind == catalog.Song {
			songs = append(songs, row.MBID)
		}
	}
	owned, err := h.Repository.Owned(ctx, user, songs)
	if err != nil {
		return nil, err
	}
	results := make([]musicResult, len(rows))
	for i, row := range rows {
		results[i] = newMusicResult(row.Identity, owned[row.MBID])
	}
	return results, nil
}
