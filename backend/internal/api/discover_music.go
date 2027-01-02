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
	ReleaseType    string `json:"releaseType,omitempty"` // absent when unknown
	TrackID        int64  `json:"trackId,omitempty"`
	IndexRef       string `json:"indexRef,omitempty"`
	SourceID       string `json:"sourceId,omitempty"` // published catalog only, as in /catalog/search
	CanSave        bool   `json:"canSave,omitempty"`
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
	switch {
	case errors.Is(err, catalog.ErrInvalid):
		writeLibraryError(w, 400, "INVALID_REQUEST", "invalid music request")
	case errors.Is(err, catalog.ErrNotFound):
		writeLibraryError(w, 404, "NOT_FOUND", "release unavailable")
	default:
		writeLibraryError(w, 503, "MUSIC_UNAVAILABLE", "music information is unavailable")
	}
}

func newMusicResult(e catalog.Entry) musicResult {
	r := musicResult{Identity: e.Identity, Version: e.Version, ReleaseType: e.ReleaseType,
		TrackID: e.TrackID, IndexRef: e.IndexRef, SourceID: e.SourceID, CanSave: e.CanSave}
	switch e.Kind {
	case catalog.Song:
		r.CoverGroupMBID = e.AlbumMBID
	case catalog.Album:
		r.CoverGroupMBID = e.MBID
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
	s.WidestFirst = true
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
	found, err := h.Repository.Search(ctx, user, s, time.Now().In(h.Location))
	if errors.Is(err, catalog.ErrUnpublished) {
		if h.MetadataIndex == nil {
			return musicPage{}, errNoLocalMusic
		}
		page.Source = "index"
		found, err = h.MetadataIndex.Music(ctx, s)
		if err != nil && !errors.Is(err, catalog.ErrInvalid) {
			return musicPage{}, errNoLocalMusic // MusicBrainz can still answer
		}
		if err == nil {
			err = h.markOwned(ctx, user, found.Results)
		}
	}
	if err != nil {
		return musicPage{}, err
	}
	page.AsOf, page.Match, page.HasMore = &found.AsOf, found.Match, found.HasMore
	for _, e := range found.Results {
		page.Results = append(page.Results, newMusicResult(e))
	}
	return page, nil
}

// liveMusic fails only if MusicBrainz answered nothing at all, so until it has,
// a busy reply is asked again for as long as the budget lasts. After that it
// ends the attempt with what there is. One kind is asked at a time: the shared
// pacer would queue them anyway.
func (h *CatalogHandlers) liveMusic(ctx context.Context, user uuid.UUID, s catalog.Search) (musicPage, error) {
	if h.LiveMusic == nil {
		return musicPage{}, catalog.ErrUnavailable
	}
	kinds := []string{s.Kind}
	if s.Kind == "" || s.Kind == "all" {
		kinds = []string{catalog.Song, catalog.Artist, catalog.Album}
	}
	upstream, cancel := context.WithTimeout(ctx, h.liveBudget)
	defer cancel()
	var hits []catalog.Hit
	answered := 0
	for _, kind := range kinds {
		ask := func() ([]catalog.Record, error) { return h.LiveMusic(upstream, kind, s.Text, s.ArtistMBID) }
		var rows []catalog.Record
		var err error
		if answered == 0 {
			rows, err = whileBusy(upstream, ask)
		} else {
			rows, err = ask()
		}
		if err != nil {
			if upstream.Err() != nil || errors.Is(err, musicbrainz.ErrCatalogBusy) {
				break
			}
			continue
		}
		answered++
		for _, row := range rows {
			hits = append(hits, catalog.Hit{Record: row, Entry: catalog.Entry{Identity: row.Identity, ReleaseType: row.ReleaseType}})
		}
	}
	if answered == 0 {
		return musicPage{}, catalog.ErrUnavailable
	}
	key := textfold.Words(s.Text)
	if s.Text == "" {
		slices.SortStableFunc(hits, func(a, b catalog.Hit) int {
			return cmp.Or(cmp.Compare(b.Record.Weight, a.Record.Weight), cmp.Compare(b.Entry.ReleaseDate, a.Entry.ReleaseDate),
				cmp.Compare(a.Entry.Title, b.Entry.Title), cmp.Compare(a.Entry.MBID, b.Entry.MBID))
		})
	} else {
		key = cmp.Or(key, textfold.Fold(s.Text))
		catalog.Rank(hits, key)
	}
	ranked, match := catalog.Leading(hits, s.Kind, key)
	end := min(s.Offset+s.Limit, len(ranked))
	shown := ranked[min(s.Offset, end):end]
	entries := make([]catalog.Entry, len(shown))
	for i, hit := range shown {
		entries[i] = hit.Entry
	}
	if err := h.markOwned(ctx, user, entries); err != nil {
		return musicPage{}, err
	}
	page := musicPage{Source: "musicbrainz", Match: match, Partial: answered < len(kinds), Results: make([]musicResult, len(shown))}
	for i := range shown {
		page.Results[i] = newMusicResult(entries[i])
	}
	// Every page is cut from the same cached first pages. If one is missing
	// now and arrives later, the next page would be cut from another list.
	page.HasMore = end < len(ranked) && end <= catalog.MaxOffset && !page.Partial
	return page, nil
}

func (h *CatalogHandlers) markOwned(ctx context.Context, user uuid.UUID, entries []catalog.Entry) error {
	var songs []string
	for _, e := range entries {
		if e.Kind == catalog.Song {
			songs = append(songs, e.MBID)
		}
	}
	owned, err := h.Repository.Owned(ctx, user, songs)
	for i := range entries {
		entries[i].TrackID = owned[entries[i].MBID]
	}
	return err
}
