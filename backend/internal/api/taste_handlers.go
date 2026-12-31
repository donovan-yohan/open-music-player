package api

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"slices"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/discovery"
	"github.com/openmusicplayer/backend/internal/taste"
)

func (h *CatalogHandlers) tastePicks(_ http.ResponseWriter, r *http.Request, user uuid.UUID) (any, error) {
	if r.URL.RawQuery != "" {
		return nil, catalog.ErrInvalid
	}
	ctx := r.Context()
	p, err := h.Repository.Taste(ctx, user)
	if err != nil {
		return nil, err
	}
	now := time.Now().In(h.Location)
	page, err := h.Repository.TastePicks(ctx, user, p.Revision, h.SimilarArtistAlgorithm, now)
	if errors.Is(err, catalog.ErrUnpublished) {
		if len(p.OnlineArtists) > 0 && h.TasteOnline != nil {
			return h.TasteOnline.Picks(ctx, user, p, now)
		}
		local, readErr := h.Repository.ListeningTaste(ctx, user)
		if readErr != nil {
			return nil, readErr
		}
		if local.Revision != p.Revision {
			return nil, catalog.ErrChanged
		}
		if len(local.Songs) == 0 {
			return taste.Empty(p.Revision, "none", "no_profile"), nil
		}
		if len(p.OnlineArtists) == 0 && h.MetadataIndex != nil {
			page, err = discovery.IndexTastePicks(ctx, h.Repository, h.MetadataIndex, user, local, now)
		} else {
			page, err = taste.Empty(p.Revision, "none", "no_catalog"), nil
		}
	}
	// Older clients accept "none" only for no_profile. Issue a page-only ID
	// for local results before the first import, never an import write token.
	if page.Revision == taste.NoRevision && page.Status != "no_profile" {
		page.Revision = uuid.NewString()
	}
	return page, err
}

type tasteEndpoint struct {
	*CatalogHandlers
	multiSource bool
}

// An older client labels every sample as YouTube. It cannot review a combined
// selection, including the samples that would leave the server for matching.
func (h tasteEndpoint) checkReview(ctx context.Context, user uuid.UUID, revision string) error {
	if h.multiSource {
		return nil
	}
	p, err := h.Repository.Taste(ctx, user)
	if err != nil {
		return err
	}
	if p.Revision != revision || len(p.Imports.Spotify) != 0 {
		return catalog.ErrChanged
	}
	return nil
}

func (h tasteEndpoint) tasteSummary(_ http.ResponseWriter, r *http.Request, user uuid.UUID) (any, error) {
	if r.URL.RawQuery != "" {
		return nil, catalog.ErrInvalid
	}
	p, err := h.Repository.Taste(r.Context(), user)
	if err != nil {
		return nil, err
	}
	if !h.multiSource && len(p.Imports.Spotify) != 0 {
		return nil, catalog.ErrChanged
	}
	return h.describeTaste(r.Context(), p), nil
}

func (h tasteEndpoint) describeTaste(ctx context.Context, p taste.Profile) any {
	s := p.Summary()
	if h.TasteOnline != nil && s.SongCount > 0 && s.OnlineArtistCount == 0 {
		_, err := h.Repository.Publication(ctx)
		s.CanMatch = errors.Is(err, catalog.ErrUnpublished)
	}
	if !h.multiSource {
		return s
	}
	return struct {
		taste.Summary
		Imports map[taste.Source]taste.SelectionSummary `json:"imports"`
	}{s, p.Imports.Summaries()}
}

func (h tasteEndpoint) matchTaste(w http.ResponseWriter, r *http.Request, user uuid.UUID) (any, error) {
	select {
	case h.tasteWrites <- struct{}{}:
		defer func() { <-h.tasteWrites }()
	default:
		return nil, catalog.ErrUnavailable
	}
	var revision string
	var enabled bool
	fields, err := catalogBody(w, r, map[string]any{"revision": &revision, "enabled": &enabled})
	if err != nil || !catalog.ValidID(revision) || !fields["enabled"] {
		return nil, catalog.ErrInvalid
	}
	if err := h.checkReview(r.Context(), user, revision); err != nil {
		return nil, err
	}
	var p taste.Profile
	if enabled {
		if h.TasteOnline == nil {
			return nil, catalog.ErrUnavailable
		}
		p, err = h.TasteOnline.Match(r.Context(), user, revision)
	} else {
		p, err = h.Repository.LinkTaste(r.Context(), user, revision, nil)
	}
	if err != nil {
		return nil, err
	}
	return h.describeTaste(r.Context(), p), nil
}

func (h tasteEndpoint) replaceTaste(w http.ResponseWriter, r *http.Request, user uuid.UUID) (any, error) {
	select {
	case h.tasteWrites <- struct{}{}:
		defer func() { <-h.tasteWrites }()
	default:
		return nil, catalog.ErrUnavailable
	}
	var revision string
	var remove bool
	var raw json.RawMessage
	source := taste.YouTube
	allowed := map[string]any{"revision": &revision, "songs": &raw, "remove": &remove}
	if h.multiSource {
		allowed["source"] = &source
	}
	fields, err := boundedCatalogBody(w, r, 2<<20, allowed)
	if err != nil || (revision != taste.NoRevision && !catalog.ValidID(revision)) || fields["remove"] != remove || fields["songs"] == remove ||
		fields["source"] != h.multiSource || (source != taste.YouTube && source != taste.Spotify) {
		return nil, catalog.ErrInvalid
	}
	var songs []taste.Song
	if !remove {
		songs, err = decodeTasteSongs(raw)
		if err != nil {
			return nil, err
		}
	}
	if err := h.checkReview(r.Context(), user, revision); err != nil {
		return nil, err
	}
	saved, err := h.Repository.ReplaceTaste(r.Context(), user, revision, source, songs)
	if err != nil {
		return nil, err
	}
	return h.describeTaste(r.Context(), saved), nil
}

// Decode only the reviewed selection. Refuse extra fields at both levels,
// including well-formed but raw history, video URLs and caller-supplied identities.
func decodeTasteSongs(raw []byte) ([]taste.Song, error) {
	d := json.NewDecoder(bytes.NewReader(raw))
	if token, err := d.Token(); err != nil || token != json.Delim('[') {
		return nil, catalog.ErrInvalid
	}
	var songs []taste.Song
	seen := make(map[[2]string]bool)
	for d.More() {
		var encoded json.RawMessage
		if len(songs) >= taste.MaxSongs || d.Decode(&encoded) != nil {
			return nil, catalog.ErrInvalid
		}
		var song taste.Song
		_, err := catalogFields(encoded, map[string]any{"artist": &song.Artist, "title": &song.Title, "weight": &song.Weight})
		if err != nil || !song.Valid() {
			return nil, catalog.ErrInvalid
		}
		k := [2]string{taste.Key(song.Artist), taste.Key(song.Title)}
		if seen[k] {
			return nil, catalog.ErrInvalid
		}
		seen[k] = true
		songs = append(songs, song)
	}
	if end, err := d.Token(); err != nil || end != json.Delim(']') || len(songs) == 0 || d.Decode(new(any)) != io.EOF {
		return nil, catalog.ErrInvalid
	}
	slices.SortFunc(songs, taste.CompareSongs)
	return songs, nil
}
