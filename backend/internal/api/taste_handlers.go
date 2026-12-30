package api

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"slices"
	"strings"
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
	if len(p.Songs) == 0 {
		return taste.Empty(p.Revision, "none", "no_profile"), nil
	}
	now := time.Now().In(h.Location)
	page, err := h.Repository.TastePicks(ctx, user, p.Revision, h.SimilarArtistAlgorithm, now)
	if errors.Is(err, catalog.ErrUnpublished) {
		if len(p.OnlineArtists) > 0 && h.TasteOnline != nil {
			return h.TasteOnline.Picks(ctx, user, p, now)
		}
		if len(p.OnlineArtists) == 0 && h.MetadataIndex != nil {
			return discovery.IndexTastePicks(ctx, h.Repository, h.MetadataIndex, user, p, now)
		}
		return taste.Empty(p.Revision, "none", "no_catalog"), nil
	}
	return page, err
}

func (h *CatalogHandlers) tasteSummary(_ http.ResponseWriter, r *http.Request, user uuid.UUID) (any, error) {
	if r.URL.RawQuery != "" {
		return nil, catalog.ErrInvalid
	}
	p, err := h.Repository.Taste(r.Context(), user)
	if err != nil {
		return nil, err
	}
	return h.describeTaste(r.Context(), p), nil
}

func (h *CatalogHandlers) describeTaste(ctx context.Context, p taste.Profile) taste.Summary {
	s := p.Summary()
	if h.TasteOnline != nil && s.SongCount > 0 && s.OnlineArtistCount == 0 {
		_, err := h.Repository.Publication(ctx)
		s.CanMatch = errors.Is(err, catalog.ErrUnpublished)
	}
	return s
}

func (h *CatalogHandlers) matchTaste(w http.ResponseWriter, r *http.Request, user uuid.UUID) (any, error) {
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

func (h *CatalogHandlers) replaceTaste(w http.ResponseWriter, r *http.Request, user uuid.UUID) (any, error) {
	select {
	case h.tasteWrites <- struct{}{}:
		defer func() { <-h.tasteWrites }()
	default:
		return nil, catalog.ErrUnavailable
	}
	var p taste.Profile
	var remove bool
	var raw json.RawMessage
	fields, err := boundedCatalogBody(w, r, 2<<20, map[string]any{"revision": &p.Revision, "songs": &raw, "remove": &remove})
	if err != nil || (p.Revision != taste.NoRevision && !catalog.ValidID(p.Revision)) || fields["remove"] != remove || fields["songs"] == remove {
		return nil, catalog.ErrInvalid
	}
	if !remove {
		p.Songs, err = decodeTasteSongs(raw)
		if err != nil {
			return nil, err
		}
	}
	saved, err := h.Repository.ReplaceTaste(r.Context(), user, p)
	if err != nil {
		return nil, err
	}
	return h.describeTaste(r.Context(), saved), nil
}

// Decode only the phone's bounded summary. Refuse extra fields at both levels,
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
	slices.SortFunc(songs, func(a, b taste.Song) int {
		return cmp.Or(cmp.Compare(b.Weight, a.Weight), strings.Compare(a.Artist, b.Artist), strings.Compare(a.Title, b.Title))
	})
	return songs, nil
}
