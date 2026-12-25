package api

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
	"strconv"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/db"
)

// playlistRepository is the playlist persistence these routes actually use.
//
// It is declared consumer-side, the way playback.go and stems.go already do, so
// the handlers can be exercised with fakes instead of a live Postgres. The
// concrete *db.PlaylistRepository satisfies it without changing the repository.
type playlistRepository interface {
	Create(ctx context.Context, playlist *db.Playlist) error
	GetByID(ctx context.Context, id int64) (*db.Playlist, error)
	GetByIDWithTracks(ctx context.Context, id int64) (*db.PlaylistWithTracks, error)
	GetByUserID(ctx context.Context, userID uuid.UUID, params db.ListPlaylistsParams) ([]db.PlaylistWithTracks, int, error)
	Update(ctx context.Context, playlist *db.Playlist) error
	Delete(ctx context.Context, id int64) error
	AddTracks(ctx context.Context, playlistID int64, trackIDs []int64) (db.AddTracksResult, error)
	AddTracksToPrivatePlaylist(ctx context.Context, playlistID int64, trackIDs []int64) (db.AddTracksResult, error)
	RemoveTrack(ctx context.Context, playlistID, trackID int64) error
	RemoveTracks(ctx context.Context, playlistID int64, trackIDs []int64) error
	ReorderTrack(ctx context.Context, playlistID, trackID int64, newPosition int) error
}

// playlistTrackRepository is the one track lookup AddTracks needs to reject an
// unknown track ID before any membership row is written. It stays separate from
// playlistRepository because tracks and playlists are different stores, and a
// test that only cares about membership should not have to stub track reads.
type playlistTrackRepository interface {
	GetByID(ctx context.Context, id int64) (*db.Track, error)
}

// playlistMetadataOverrideRepository is the display-layer merge that renders the
// caller's per-user metadata overrides (issue #344) onto already-loaded tracks.
type playlistMetadataOverrideRepository interface {
	ApplyToTracks(ctx context.Context, userID uuid.UUID, tracks []*db.Track) error
}

type PlaylistHandlers struct {
	playlistRepo playlistRepository
	trackRepo    playlistTrackRepository
	// overrideRepo is optional. When set, playlist track payloads render the caller's
	// per-user metadata overrides (issue #344) so a playlist queued into the player
	// shows the same edited title/artist/album as the library.
	overrideRepo playlistMetadataOverrideRepository
}

func NewPlaylistHandlers(playlistRepo playlistRepository, trackRepo playlistTrackRepository) *PlaylistHandlers {
	return NewPlaylistHandlersWithMetadataOverrides(playlistRepo, trackRepo, nil)
}

func NewPlaylistHandlersWithMetadataOverrides(
	playlistRepo playlistRepository,
	trackRepo playlistTrackRepository,
	overrideRepo playlistMetadataOverrideRepository,
) *PlaylistHandlers {
	// The override repository is optional and the read paths treat nil as "no
	// overrides". A nil *db.TrackMetadataOverrideRepository stored in an
	// interface still tests non-nil and would panic on the first override read,
	// so normalize it back to a nil interface and keep that contract intact.
	if repo, ok := overrideRepo.(*db.TrackMetadataOverrideRepository); ok && repo == nil {
		overrideRepo = nil
	}
	return &PlaylistHandlers{
		playlistRepo: playlistRepo,
		trackRepo:    trackRepo,
		overrideRepo: overrideRepo,
	}
}

// Request/Response types

type CreatePlaylistRequest struct {
	Name        string `json:"name"`
	Description string `json:"description,omitempty"`
	CoverURL    string `json:"coverUrl,omitempty"`
	IsPublic    bool   `json:"isPublic,omitempty"`
}

type UpdatePlaylistRequest struct {
	Name        string `json:"name"`
	Description string `json:"description,omitempty"`
	CoverURL    string `json:"coverUrl,omitempty"`
	IsPublic    bool   `json:"isPublic,omitempty"`
}

type AddTracksRequest struct {
	TrackIDs []int64 `json:"trackIds"`
}

type BatchRemoveTracksRequest struct {
	TrackIDs []int64 `json:"trackIds"`
}

type AddTracksResponse struct {
	Added    []int64          `json:"added"`
	Skipped  []int64          `json:"skipped"`
	Playlist PlaylistResponse `json:"playlist"`
}

type ReorderTrackRequest struct {
	TrackID     int64 `json:"trackId"`
	NewPosition int   `json:"newPosition"`
}

type PlaylistResponse struct {
	ID          int64     `json:"id"`
	Name        string    `json:"name"`
	Description string    `json:"description,omitempty"`
	CoverURL    string    `json:"coverUrl,omitempty"`
	IsPublic    bool      `json:"isPublic"`
	TrackCount  int       `json:"trackCount"`
	DurationMs  int64     `json:"durationMs"`
	CreatedAt   time.Time `json:"createdAt"`
	UpdatedAt   time.Time `json:"updatedAt"`
}

type PlaylistWithTracksResponse struct {
	// This owner-only projection is emitted only after the route's ownership check.
	CanManage   bool            `json:"canManage"`
	ID          int64           `json:"id"`
	Name        string          `json:"name"`
	Description string          `json:"description,omitempty"`
	CoverURL    string          `json:"coverUrl,omitempty"`
	IsPublic    bool            `json:"isPublic"`
	TrackCount  int             `json:"trackCount"`
	DurationMs  int64           `json:"durationMs"`
	CreatedAt   time.Time       `json:"createdAt"`
	UpdatedAt   time.Time       `json:"updatedAt"`
	Tracks      []TrackResponse `json:"tracks"`
}

type TrackResponse struct {
	ID                int64           `json:"id"`
	Title             string          `json:"title"`
	Artist            string          `json:"artist,omitempty"`
	Album             string          `json:"album,omitempty"`
	DurationMs        int             `json:"durationMs,omitempty"`
	FileSizeBytes     int64           `json:"fileSizeBytes,omitempty"`
	Codec             string          `json:"codec,omitempty"`
	BitrateKbps       int             `json:"bitrateKbps,omitempty"`
	SampleRateHz      int             `json:"sampleRateHz,omitempty"`
	Channels          int             `json:"channels,omitempty"`
	ContentType       string          `json:"contentType,omitempty"`
	MBRecordingID     *uuid.UUID      `json:"mbRecordingId,omitempty"`
	MBReleaseID       *uuid.UUID      `json:"mbReleaseId,omitempty"`
	MBArtistID        *uuid.UUID      `json:"mbArtistId,omitempty"`
	AnalysisStatus    string          `json:"analysisStatus,omitempty"`
	AnalysisSummary   json.RawMessage `json:"analysisSummary,omitempty"`
	AnalysisUpdatedAt string          `json:"analysisUpdatedAt,omitempty"`
	// HasMetadataOverride reports that title/artist/album carry the caller's manual
	// correction rather than the canonical track values (issue #344).
	HasMetadataOverride bool `json:"hasMetadataOverride,omitempty"`
	// ArtworkURL is the cover Library and Recent show for the same track.
	ArtworkURL string `json:"artworkUrl,omitempty"`
}

type PaginatedPlaylistResponse struct {
	Data   []PlaylistResponse `json:"data"`
	Total  int                `json:"total"`
	Limit  int                `json:"limit"`
	Offset int                `json:"offset"`
}

// ListPlaylists handles GET /api/v1/playlists
func (h *PlaylistHandlers) ListPlaylists(w http.ResponseWriter, r *http.Request) {
	userCtx := auth.GetUserFromContext(r.Context())
	if userCtx == nil {
		writePlaylistError(w, http.StatusUnauthorized, "UNAUTHORIZED", "not authenticated")
		return
	}

	limit, offset := parsePlaylistPagination(r)

	params := db.ListPlaylistsParams{
		Query:  r.URL.Query().Get("q"),
		Sort:   r.URL.Query().Get("sort"),
		Order:  r.URL.Query().Get("order"),
		Limit:  limit,
		Offset: offset,
	}

	playlists, total, err := h.playlistRepo.GetByUserID(r.Context(), userCtx.UserID, params)
	if err != nil {
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to list playlists")
		return
	}

	responses := make([]PlaylistResponse, 0, len(playlists))
	for _, p := range playlists {
		responses = append(responses, newPlaylistResponse(p.Playlist, p.TrackCount, p.DurationMs))
	}

	writePlaylistJSON(w, http.StatusOK, PaginatedPlaylistResponse{
		Data:   responses,
		Total:  total,
		Limit:  limit,
		Offset: offset,
	})
}

// CreatePlaylist handles POST /api/v1/playlists
func (h *PlaylistHandlers) CreatePlaylist(w http.ResponseWriter, r *http.Request) {
	userCtx := auth.GetUserFromContext(r.Context())
	if userCtx == nil {
		writePlaylistError(w, http.StatusUnauthorized, "UNAUTHORIZED", "not authenticated")
		return
	}

	var req CreatePlaylistRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "invalid request body")
		return
	}

	if req.Name == "" {
		writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "name is required")
		return
	}

	playlist := &db.Playlist{
		UserID:      userCtx.UserID,
		Name:        req.Name,
		Description: sql.NullString{String: req.Description, Valid: req.Description != ""},
		CoverURL:    sql.NullString{String: req.CoverURL, Valid: req.CoverURL != ""},
		IsPublic:    req.IsPublic,
	}

	if err := h.playlistRepo.Create(r.Context(), playlist); err != nil {
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to create playlist")
		return
	}

	writePlaylistJSON(w, http.StatusCreated, newPlaylistResponse(*playlist, 0, 0))
}

// GetPlaylist handles GET /api/v1/playlists/{id}
func (h *PlaylistHandlers) GetPlaylist(w http.ResponseWriter, r *http.Request) {
	userCtx := auth.GetUserFromContext(r.Context())
	if userCtx == nil {
		writePlaylistError(w, http.StatusUnauthorized, "UNAUTHORIZED", "not authenticated")
		return
	}

	playlistID, err := parsePlaylistID(r)
	if err != nil {
		writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "invalid playlist ID")
		return
	}

	playlist, err := h.playlistRepo.GetByIDWithTracks(r.Context(), playlistID)
	if err != nil {
		if errors.Is(err, db.ErrPlaylistNotFound) {
			writePlaylistError(w, http.StatusNotFound, "NOT_FOUND", "playlist not found")
			return
		}
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to get playlist")
		return
	}

	// Check ownership
	if playlist.UserID != userCtx.UserID {
		writePlaylistError(w, http.StatusForbidden, "FORBIDDEN", "not authorized to access this playlist")
		return
	}

	trackResponses, err := h.mapTrackResponsesForUser(r.Context(), userCtx.UserID, playlist.Tracks)
	if err != nil {
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to load track metadata")
		return
	}
	writePlaylistJSON(w, http.StatusOK, newPlaylistWithTracksResponse(playlist, trackResponses))
}

// UpdatePlaylist handles PUT /api/v1/playlists/{id}
func (h *PlaylistHandlers) UpdatePlaylist(w http.ResponseWriter, r *http.Request) {
	userCtx := auth.GetUserFromContext(r.Context())
	if userCtx == nil {
		writePlaylistError(w, http.StatusUnauthorized, "UNAUTHORIZED", "not authenticated")
		return
	}

	playlistID, err := parsePlaylistID(r)
	if err != nil {
		writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "invalid playlist ID")
		return
	}

	// Check ownership
	playlist, err := h.playlistRepo.GetByID(r.Context(), playlistID)
	if err != nil {
		if errors.Is(err, db.ErrPlaylistNotFound) {
			writePlaylistError(w, http.StatusNotFound, "NOT_FOUND", "playlist not found")
			return
		}
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to get playlist")
		return
	}

	if playlist.UserID != userCtx.UserID {
		writePlaylistError(w, http.StatusForbidden, "FORBIDDEN", "not authorized to modify this playlist")
		return
	}

	var req UpdatePlaylistRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "invalid request body")
		return
	}

	if req.Name == "" {
		writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "name is required")
		return
	}

	playlist.Name = req.Name
	playlist.Description = sql.NullString{String: req.Description, Valid: req.Description != ""}
	playlist.CoverURL = sql.NullString{String: req.CoverURL, Valid: req.CoverURL != ""}
	playlist.IsPublic = req.IsPublic

	if err := h.playlistRepo.Update(r.Context(), playlist); err != nil {
		if errors.Is(err, db.ErrPlaylistPrivateTracks) {
			writePlaylistError(w, http.StatusConflict, "PRIVATE_TRACKS", "a playlist containing private tracks cannot be made public")
			return
		}
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to update playlist")
		return
	}

	// Get updated playlist with track count
	updatedPlaylist, err := h.playlistRepo.GetByIDWithTracks(r.Context(), playlistID)
	if err != nil {
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to get updated playlist")
		return
	}

	writePlaylistJSON(w, http.StatusOK, newPlaylistResponse(updatedPlaylist.Playlist, updatedPlaylist.TrackCount, updatedPlaylist.DurationMs))
}

// DeletePlaylist handles DELETE /api/v1/playlists/{id}
func (h *PlaylistHandlers) DeletePlaylist(w http.ResponseWriter, r *http.Request) {
	userCtx := auth.GetUserFromContext(r.Context())
	if userCtx == nil {
		writePlaylistError(w, http.StatusUnauthorized, "UNAUTHORIZED", "not authenticated")
		return
	}

	playlistID, err := parsePlaylistID(r)
	if err != nil {
		writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "invalid playlist ID")
		return
	}

	// Check ownership
	playlist, err := h.playlistRepo.GetByID(r.Context(), playlistID)
	if err != nil {
		if errors.Is(err, db.ErrPlaylistNotFound) {
			writePlaylistError(w, http.StatusNotFound, "NOT_FOUND", "playlist not found")
			return
		}
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to get playlist")
		return
	}

	if playlist.UserID != userCtx.UserID {
		writePlaylistError(w, http.StatusForbidden, "FORBIDDEN", "not authorized to delete this playlist")
		return
	}

	if err := h.playlistRepo.Delete(r.Context(), playlistID); err != nil {
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to delete playlist")
		return
	}

	w.WriteHeader(http.StatusNoContent)
}

// AddTracks handles POST /api/v1/playlists/{id}/tracks
func (h *PlaylistHandlers) AddTracks(w http.ResponseWriter, r *http.Request) {
	h.addTracks(w, r, false)
}

// AddTracksToPrivatePlaylist uses a distinct route so older servers cannot ignore the privacy requirement.
func (h *PlaylistHandlers) AddTracksToPrivatePlaylist(w http.ResponseWriter, r *http.Request) {
	h.addTracks(w, r, true)
}

func (h *PlaylistHandlers) addTracks(w http.ResponseWriter, r *http.Request, requirePrivate bool) {
	userCtx := auth.GetUserFromContext(r.Context())
	if userCtx == nil {
		writePlaylistError(w, http.StatusUnauthorized, "UNAUTHORIZED", "not authenticated")
		return
	}

	playlistID, err := parsePlaylistID(r)
	if err != nil {
		writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "invalid playlist ID")
		return
	}

	// Check ownership
	playlist, err := h.playlistRepo.GetByID(r.Context(), playlistID)
	if err != nil {
		if errors.Is(err, db.ErrPlaylistNotFound) {
			writePlaylistError(w, http.StatusNotFound, "NOT_FOUND", "playlist not found")
			return
		}
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to get playlist")
		return
	}

	if playlist.UserID != userCtx.UserID || (requirePrivate && playlist.IsPublic) {
		writePlaylistError(w, http.StatusForbidden, "FORBIDDEN", "not authorized to modify this playlist")
		return
	}

	var req AddTracksRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "invalid request body")
		return
	}

	if len(req.TrackIDs) == 0 {
		writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "trackIds is required")
		return
	}

	// Check the shared prefix for legacy missing-ID errors. Once a private
	// candidate is seen, the locked batch must choose the first unavailable
	// ID; probing later IDs here would disclose that the private one exists.
	for _, trackID := range req.TrackIDs {
		track, err := h.trackRepo.GetByID(r.Context(), trackID)
		if err != nil {
			if errors.Is(err, db.ErrTrackNotFound) {
				writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "track not found: "+strconv.FormatInt(trackID, 10))
				return
			}
			writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to verify track")
			return
		}
		if track.Private {
			break
		}
	}

	add := h.playlistRepo.AddTracks
	if requirePrivate {
		add = h.playlistRepo.AddTracksToPrivatePlaylist
	}
	report, err := add(r.Context(), playlistID, req.TrackIDs)
	if err != nil {
		if errors.Is(err, db.ErrPlaylistPublic) {
			writePlaylistError(w, http.StatusForbidden, "FORBIDDEN", "not authorized to modify this playlist")
			return
		}
		var unavailable db.PlaylistTrackUnavailableError
		if errors.As(err, &unavailable) {
			writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "track not found: "+strconv.FormatInt(unavailable.TrackID, 10))
			return
		}
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to add tracks")
		return
	}

	// Return updated playlist alongside the added/skipped report
	updatedPlaylist, err := h.playlistRepo.GetByIDWithTracks(r.Context(), playlistID)
	if err != nil {
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to get updated playlist")
		return
	}

	writePlaylistJSON(w, http.StatusOK, AddTracksResponse{
		Added:    report.Added,
		Skipped:  report.Skipped,
		Playlist: newPlaylistResponse(updatedPlaylist.Playlist, updatedPlaylist.TrackCount, updatedPlaylist.DurationMs),
	})
}

// BatchRemoveTracks handles POST /api/v1/playlists/{id}/tracks/batch-remove
func (h *PlaylistHandlers) BatchRemoveTracks(w http.ResponseWriter, r *http.Request) {
	userCtx := auth.GetUserFromContext(r.Context())
	if userCtx == nil {
		writePlaylistError(w, http.StatusUnauthorized, "UNAUTHORIZED", "not authenticated")
		return
	}

	playlistID, err := parsePlaylistID(r)
	if err != nil {
		writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "invalid playlist ID")
		return
	}

	// Check ownership
	playlist, err := h.playlistRepo.GetByID(r.Context(), playlistID)
	if err != nil {
		if errors.Is(err, db.ErrPlaylistNotFound) {
			writePlaylistError(w, http.StatusNotFound, "NOT_FOUND", "playlist not found")
			return
		}
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to get playlist")
		return
	}

	if playlist.UserID != userCtx.UserID {
		writePlaylistError(w, http.StatusForbidden, "FORBIDDEN", "not authorized to modify this playlist")
		return
	}

	var req BatchRemoveTracksRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "invalid request body")
		return
	}

	if len(req.TrackIDs) == 0 {
		writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "trackIds is required")
		return
	}

	if err := h.playlistRepo.RemoveTracks(r.Context(), playlistID, req.TrackIDs); err != nil {
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to remove tracks")
		return
	}

	// Return updated playlist with tracks
	updatedPlaylist, err := h.playlistRepo.GetByIDWithTracks(r.Context(), playlistID)
	if err != nil {
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to get updated playlist")
		return
	}

	trackResponses, err := h.mapTrackResponsesForUser(r.Context(), userCtx.UserID, updatedPlaylist.Tracks)
	if err != nil {
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to load track metadata")
		return
	}
	writePlaylistJSON(w, http.StatusOK, newPlaylistWithTracksResponse(updatedPlaylist, trackResponses))
}

// RemoveTrack handles DELETE /api/v1/playlists/{id}/tracks/{trackId}
func (h *PlaylistHandlers) RemoveTrack(w http.ResponseWriter, r *http.Request) {
	userCtx := auth.GetUserFromContext(r.Context())
	if userCtx == nil {
		writePlaylistError(w, http.StatusUnauthorized, "UNAUTHORIZED", "not authenticated")
		return
	}

	playlistID, err := parsePlaylistID(r)
	if err != nil {
		writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "invalid playlist ID")
		return
	}

	trackID, err := parseTrackID(r)
	if err != nil {
		writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "invalid track ID")
		return
	}

	// Check ownership
	playlist, err := h.playlistRepo.GetByID(r.Context(), playlistID)
	if err != nil {
		if errors.Is(err, db.ErrPlaylistNotFound) {
			writePlaylistError(w, http.StatusNotFound, "NOT_FOUND", "playlist not found")
			return
		}
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to get playlist")
		return
	}

	if playlist.UserID != userCtx.UserID {
		writePlaylistError(w, http.StatusForbidden, "FORBIDDEN", "not authorized to modify this playlist")
		return
	}

	if err := h.playlistRepo.RemoveTrack(r.Context(), playlistID, trackID); err != nil {
		if errors.Is(err, db.ErrTrackNotInPlaylist) {
			writePlaylistError(w, http.StatusNotFound, "NOT_FOUND", "track not in playlist")
			return
		}
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to remove track")
		return
	}

	w.WriteHeader(http.StatusNoContent)
}

// ReorderTracks handles PUT /api/v1/playlists/{id}/tracks/reorder
func (h *PlaylistHandlers) ReorderTracks(w http.ResponseWriter, r *http.Request) {
	userCtx := auth.GetUserFromContext(r.Context())
	if userCtx == nil {
		writePlaylistError(w, http.StatusUnauthorized, "UNAUTHORIZED", "not authenticated")
		return
	}

	playlistID, err := parsePlaylistID(r)
	if err != nil {
		writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "invalid playlist ID")
		return
	}

	// Check ownership
	playlist, err := h.playlistRepo.GetByID(r.Context(), playlistID)
	if err != nil {
		if errors.Is(err, db.ErrPlaylistNotFound) {
			writePlaylistError(w, http.StatusNotFound, "NOT_FOUND", "playlist not found")
			return
		}
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to get playlist")
		return
	}

	if playlist.UserID != userCtx.UserID {
		writePlaylistError(w, http.StatusForbidden, "FORBIDDEN", "not authorized to modify this playlist")
		return
	}

	var req ReorderTrackRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "invalid request body")
		return
	}

	if req.TrackID == 0 {
		writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "trackId is required")
		return
	}

	if req.NewPosition < 0 {
		writePlaylistError(w, http.StatusBadRequest, "VALIDATION_ERROR", "newPosition must be non-negative")
		return
	}

	if err := h.playlistRepo.ReorderTrack(r.Context(), playlistID, req.TrackID, req.NewPosition); err != nil {
		if errors.Is(err, db.ErrTrackNotInPlaylist) {
			writePlaylistError(w, http.StatusNotFound, "NOT_FOUND", "track not in playlist")
			return
		}
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to reorder track")
		return
	}

	// Return updated playlist with tracks
	updatedPlaylist, err := h.playlistRepo.GetByIDWithTracks(r.Context(), playlistID)
	if err != nil {
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to get updated playlist")
		return
	}

	trackResponses, err := h.mapTrackResponsesForUser(r.Context(), userCtx.UserID, updatedPlaylist.Tracks)
	if err != nil {
		writePlaylistError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to load track metadata")
		return
	}
	writePlaylistJSON(w, http.StatusOK, newPlaylistWithTracksResponse(updatedPlaylist, trackResponses))
}

// Helper functions

// newPlaylistResponse builds a PlaylistResponse from a base playlist plus its
// aggregate track count and duration.
func newPlaylistResponse(p db.Playlist, trackCount int, durationMs int64) PlaylistResponse {
	resp := PlaylistResponse{
		ID:         p.ID,
		Name:       p.Name,
		IsPublic:   p.IsPublic,
		TrackCount: trackCount,
		DurationMs: durationMs,
		CreatedAt:  p.CreatedAt,
		UpdatedAt:  p.UpdatedAt,
	}
	if p.Description.Valid {
		resp.Description = p.Description.String
	}
	if p.CoverURL.Valid {
		resp.CoverURL = p.CoverURL.String
	}
	return resp
}

// newPlaylistWithTracksResponse builds a PlaylistWithTracksResponse from a
// playlist and its already-mapped track responses.
func newPlaylistWithTracksResponse(p *db.PlaylistWithTracks, tracks []TrackResponse) PlaylistWithTracksResponse {
	resp := PlaylistWithTracksResponse{
		CanManage:  true,
		ID:         p.ID,
		Name:       p.Name,
		IsPublic:   p.IsPublic,
		TrackCount: p.TrackCount,
		DurationMs: p.DurationMs,
		CreatedAt:  p.CreatedAt,
		UpdatedAt:  p.UpdatedAt,
		Tracks:     tracks,
	}
	if p.Description.Valid {
		resp.Description = p.Description.String
	}
	if p.CoverURL.Valid {
		resp.CoverURL = p.CoverURL.String
	}
	return resp
}

// mapTrackResponsesForUser applies the caller's per-user metadata overrides
// (issue #344) before converting repository tracks into API track responses, so
// playlist payloads match what the library shows.
func (h *PlaylistHandlers) mapTrackResponsesForUser(ctx context.Context, userID uuid.UUID, in []db.Track) ([]TrackResponse, error) {
	if err := applyMetadataOverridesToTracks(ctx, h.overrideRepo, userID, in); err != nil {
		return nil, err
	}
	return mapTrackResponses(in), nil
}

// mapTrackResponses converts repository tracks into API track responses.
func mapTrackResponses(in []db.Track) []TrackResponse {
	tracks := make([]TrackResponse, 0, len(in))
	for _, t := range in {
		track := TrackResponse{
			ID:            t.ID,
			Title:         t.Title,
			MBRecordingID: t.MBRecordingID,
			MBReleaseID:   t.MBReleaseID,
			MBArtistID:    t.MBArtistID,
		}
		if t.Artist.Valid {
			track.Artist = t.Artist.String
		}
		if t.Album.Valid {
			track.Album = t.Album.String
		}
		if t.DurationMs.Valid {
			track.DurationMs = int(t.DurationMs.Int32)
		}
		if t.FileSizeBytes.Valid {
			track.FileSizeBytes = t.FileSizeBytes.Int64
		}
		if t.Codec.Valid {
			track.Codec = t.Codec.String
		}
		if t.BitrateKbps.Valid {
			track.BitrateKbps = int(t.BitrateKbps.Int32)
		}
		if t.SampleRateHz.Valid {
			track.SampleRateHz = int(t.SampleRateHz.Int32)
		}
		if t.Channels.Valid {
			track.Channels = int(t.Channels.Int32)
		}
		if t.ContentType.Valid {
			track.ContentType = t.ContentType.String
		}
		if t.AnalysisStatus.Valid {
			track.AnalysisStatus = t.AnalysisStatus.String
		}
		if len(t.AnalysisSummary) > 0 && string(t.AnalysisSummary) != "{}" {
			track.AnalysisSummary = t.AnalysisSummary
		}
		if t.AnalysisUpdatedAt.Valid {
			track.AnalysisUpdatedAt = t.AnalysisUpdatedAt.Time.UTC().Format(time.RFC3339Nano)
		}
		track.HasMetadataOverride = t.HasMetadataOverride
		track.ArtworkURL = db.ResolveTrackArtwork(t).URL
		tracks = append(tracks, track)
	}
	return tracks
}

func parsePlaylistID(r *http.Request) (int64, error) {
	idStr := r.PathValue("id")
	if idStr == "" {
		return 0, errors.New("missing playlist ID")
	}
	return strconv.ParseInt(idStr, 10, 64)
}

func parseTrackID(r *http.Request) (int64, error) {
	idStr := r.PathValue("trackId")
	if idStr == "" {
		return 0, errors.New("missing track ID")
	}
	return strconv.ParseInt(idStr, 10, 64)
}

func parsePlaylistPagination(r *http.Request) (limit, offset int) {
	limit = 20
	offset = 0

	if l := r.URL.Query().Get("limit"); l != "" {
		if parsed, err := strconv.Atoi(l); err == nil && parsed > 0 {
			limit = parsed
		}
	}

	if o := r.URL.Query().Get("offset"); o != "" {
		if parsed, err := strconv.Atoi(o); err == nil && parsed >= 0 {
			offset = parsed
		}
	}

	return limit, offset
}

func writePlaylistJSON(w http.ResponseWriter, status int, data interface{}) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(data)
}

func writePlaylistError(w http.ResponseWriter, status int, code, message string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(ErrorResponse{
		Code:    code,
		Message: message,
	})
}
