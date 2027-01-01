package api

import (
	"net/http"
	"strconv"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/preview"
)

func (h *CatalogHandlers) stream(w http.ResponseWriter, r *http.Request, user uuid.UUID) (any, error) {
	q, err := catalogQuery(r, "sourceId")
	if err != nil || !catalog.ValidID(q.Get("sourceId")) {
		return nil, catalog.ErrInvalid
	}
	if h.Objects == nil {
		return nil, catalog.ErrUnavailable
	}
	mbid, id := r.PathValue("mb_id"), q.Get("sourceId")
	if err = h.Pool.Await(r.Context(), user, mbid, id); err != nil {
		return nil, err
	}
	select {
	case h.transfers <- struct{}{}:
		defer func() { <-h.transfers }()
	default:
		return nil, catalog.ErrUnavailable
	}
	grant, err := h.Repository.Audio(r.Context(), user, mbid, id)
	if err != nil {
		return nil, err
	}
	data, err := grant.Read(r.Context(), h.Objects)
	if err != nil {
		return nil, err
	}
	current, err := h.Repository.Audio(r.Context(), user, mbid, id)
	if err != nil {
		return nil, err
	}
	if current != grant || r.Context().Err() != nil {
		return nil, catalog.ErrChanged
	}
	deadline, _ := r.Context().Deadline()
	if grant.Expires.Before(deadline) {
		deadline = grant.Expires
	}
	_ = http.NewResponseController(w).SetWriteDeadline(deadline)
	if !time.Now().Before(deadline) {
		return nil, catalog.ErrChanged
	}
	headers := w.Header()
	headers.Set("Content-Type", "audio/mpeg")
	headers.Set("Content-Length", strconv.Itoa(len(data)))
	headers.Set("X-Content-Type-Options", "nosniff")
	headers.Set(preview.LengthHeader, "full")
	headers.Set("X-SoundQ-Recording-Id", mbid)
	headers.Set("X-SoundQ-Source-Id", id)
	headers.Set("X-SoundQ-Preview-Sample-Rate", strconv.Itoa(grant.Rate))
	headers.Set("X-SoundQ-Preview-Frames", strconv.Itoa(grant.Frames))
	if headers.Get("Access-Control-Allow-Origin") != "" {
		headers.Add("Access-Control-Expose-Headers", "X-SoundQ-Preview-Length, X-SoundQ-Recording-Id, X-SoundQ-Source-Id, X-SoundQ-Preview-Sample-Rate, X-SoundQ-Preview-Frames")
	}
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(data)
	return nil, nil
}

func (h *CatalogHandlers) save(w http.ResponseWriter, r *http.Request, user uuid.UUID) (any, error) {
	var in catalog.Save
	seen, err := catalogBody(w, r, map[string]any{"trackId": &in.TrackID, "sourceId": &in.SourceID, "playlistId": &in.PlaylistID, "like": &in.Like})
	if seen["like"] && (!in.Like || !seen["sourceId"] || seen["playlistId"]) {
		return nil, catalog.ErrInvalid
	}
	if err != nil || seen["trackId"] == seen["sourceId"] || (seen["trackId"] && (in.TrackID <= 0 || !seen["playlistId"])) || (seen["playlistId"] && in.PlaylistID <= 0) || (seen["sourceId"] && !catalog.ValidID(in.SourceID)) {
		return nil, catalog.ErrInvalid
	}
	mbid := r.PathValue("mb_id")
	var grant catalog.Audio
	if in.SourceID != "" {
		if err = h.Pool.Await(r.Context(), user, mbid, in.SourceID); err != nil {
			return nil, err
		}
		grant, err = h.inspectKeep(r, user, mbid, in.SourceID)
		if err != nil {
			return nil, err
		}
	}
	receipt, err := h.Repository.Save(r.Context(), user, mbid, in, grant)
	if err == nil && in.SourceID != "" && h.AnalyzeKeptSong != nil {
		h.AnalyzeKeptSong(receipt.TrackID, grant)
	}
	return receipt, err
}

// Only bound object reads occupy transfer slots. A Keep waiting on a database
// row must not starve a listener trying to start the next song.
func (h *CatalogHandlers) inspectKeep(r *http.Request, user uuid.UUID, mbid, id string) (catalog.Audio, error) {
	var zero catalog.Audio
	if h.Objects == nil {
		return zero, catalog.ErrUnavailable
	}
	select {
	case h.transfers <- struct{}{}:
		defer func() { <-h.transfers }()
	default:
		return zero, catalog.ErrUnavailable
	}
	grant, err := h.Repository.Audio(r.Context(), user, mbid, id)
	if err != nil {
		return zero, err
	}
	if !grant.CanSave {
		return zero, catalog.ErrNotFound
	}
	if _, err = grant.Read(r.Context(), h.Objects); err != nil {
		return zero, err
	}
	return grant, nil
}
