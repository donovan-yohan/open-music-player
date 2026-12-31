package api

import (
	"net/http"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/radio"
)

type starterTrack struct {
	ID     int64  `json:"id"`
	Title  string `json:"title"`
	Artist string `json:"artist"`
}

// This endpoint is an owned Library read. It doesn't accept a playlist or a
// seed ID and has no authority to add, save, play, or search elsewhere.
func (r *Router) libraryStarters(_ http.ResponseWriter, req *http.Request, user uuid.UUID) (any, error) {
	if req.URL.RawQuery != "" || req.ContentLength != 0 {
		return nil, catalog.ErrInvalid
	}
	h := r.radioHandlers
	if h == nil {
		return nil, catalog.ErrUnavailable
	}
	select {
	case h.slots <- struct{}{}:
		defer func() { <-h.slots }()
	default:
		return nil, catalog.ErrUnavailable
	}
	ctx := req.Context()
	repo := r.catalog.Repository
	candidates, revision, err := repo.LibraryStarters(ctx, user)
	if err != nil {
		return nil, err
	}
	matches, err := h.currentMatches(ctx, user, radio.StarterMatches(candidates), radio.MaxLimit)
	if err != nil {
		return nil, err
	}
	out := struct {
		Tracks []starterTrack `json:"tracks"`
	}{Tracks: []starterTrack{}}
	if len(matches) == 0 {
		return out, nil
	}
	current, err := repo.CurrentTaste(ctx, user, revision, matches...)
	if err != nil || !current {
		return out, err
	}
	for _, m := range matches {
		c := m.Candidate
		out.Tracks = append(out.Tracks, starterTrack{ID: c.ID, Title: c.Title, Artist: c.Artist})
	}
	return out, nil
}
