package api

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/stems"
)

const maxStemsRequestBytes = 4 << 10

type stemsRepository interface {
	RequestSeparation(
		ctx context.Context,
		trackID int64,
		identity db.StemsIdentity,
		sourceStorageKey string,
		sourceFileHash string,
		provenance json.RawMessage,
	) (db.TrackStems, bool, string, error)
	GetByTrackAndIdentity(ctx context.Context, trackID int64, identity db.StemsIdentity) (*db.TrackStems, error)
}

type stemsQueue interface {
	Enqueue(ctx context.Context, req stems.EnqueueRequest) (*stems.Job, bool, error)
	QueuePosition(ctx context.Context, jobID string) (int64, error)
}

type stemsTrackRepository interface {
	GetByID(ctx context.Context, id int64) (*db.Track, error)
	GetSourceFileHash(ctx context.Context, id int64) (string, error)
}

type stemsLibraryRepository interface {
	IsTrackInLibrary(ctx context.Context, userID uuid.UUID, trackID int64) (bool, error)
}

// StemsHandlers expose the opt-in, on-demand separation trigger and its status.
// There is deliberately no library-wide sweep: separation is minutes-per-track
// and ~20 MB of artifacts, so it only ever runs for tracks a user asked about.
type StemsHandlers struct {
	storage     playbackURLStorage
	stemsRepo   stemsRepository
	queue       stemsQueue
	trackRepo   stemsTrackRepository
	libraryRepo stemsLibraryRepository
}

// NewStemsHandlers accepts an absent queue for read-only service. A non-nil
// queue must have a consumer before it is wired here.
func NewStemsHandlers(
	stemsRepo stemsRepository,
	queue stemsQueue,
	trackRepo stemsTrackRepository,
	libraryRepo stemsLibraryRepository,
	storage ...playbackURLStorage,
) *StemsHandlers {
	var objects playbackURLStorage
	if len(storage) > 0 {
		objects = storage[0]
	}
	return &StemsHandlers{
		storage:     objects,
		stemsRepo:   stemsRepo,
		queue:       queue,
		trackRepo:   trackRepo,
		libraryRepo: libraryRepo,
	}
}

// StemsRequest is the optional POST body. An absent body means the default
// channel set.
type StemsRequest struct {
	ChannelSet string `json:"channelSet"`
}

// StemsRequestResponse is the trigger result. `queued` distinguishes new work
// from an idempotent no-op; `reason` explains which.
type StemsRequestResponse struct {
	TrackID          int64  `json:"trackId"`
	ChannelSet       string `json:"channelSet"`
	StemModelVersion string `json:"stemModelVersion"`
	Status           string `json:"status"`
	Queued           bool   `json:"queued"`
	QueuePosition    int64  `json:"queuePosition"`
	Reason           string `json:"reason"`
}

// StemsStatusResponse carries the durable row, including artifacts. Per-stem
// energy curves live in artifacts.energy: the stems service never writes
// track_analysis, which stays single-writer (the analyzer).
type StemMemberDownload struct {
	Channel   string    `json:"channel"`
	Key       string    `json:"key"`
	SHA256    string    `json:"sha256"`
	Bytes     int64     `json:"bytes"`
	URL       string    `json:"url"`
	ExpiresAt time.Time `json:"expiresAt"`
}
type StemsStatusResponse struct {
	MemberDownloads   []StemMemberDownload `json:"memberDownloads,omitempty"`
	Generation        int64                `json:"generation"`
	PublishedManifest json.RawMessage      `json:"publishedManifest,omitempty"`
	TrackID           int64                `json:"trackId"`
	ChannelSet        string               `json:"channelSet"`
	StemModelVersion  string               `json:"stemModelVersion"`
	SchemaVersion     int                  `json:"schemaVersion"`
	Status            string               `json:"status"`
	SourceFileHash    string               `json:"sourceFileHash,omitempty"`
	Artifacts         json.RawMessage      `json:"artifacts,omitempty"`
	Provenance        json.RawMessage      `json:"provenance,omitempty"`
	Error             string               `json:"error,omitempty"`
	RequestedAt       string               `json:"requestedAt"`
	StartedAt         string               `json:"startedAt,omitempty"`
	CompletedAt       string               `json:"completedAt,omitempty"`
	UpdatedAt         string               `json:"updatedAt"`
	QueuePosition     int64                `json:"queuePosition"`

	// Opt-in, commit-time source/publication provenance, not a playback grant.
	PublicationSourceRevision string `json:"publicationSourceRevision,omitempty"`
	PublicationMarker         string `json:"publicationMarker,omitempty"`
}

// RequestStems triggers separation for one track. It is idempotent: repeated
// calls converge on the single durable track_stems row and the single
// deterministic queue job.
func (h *StemsHandlers) RequestStems(w http.ResponseWriter, r *http.Request) {
	userCtx, trackID, ok := h.authorize(w, r, true)
	if !ok {
		return
	}

	req, err := decodeStemsRequest(w, r)
	if err != nil {
		writeLibraryError(w, http.StatusBadRequest, "INVALID_REQUEST", "invalid request body")
		return
	}
	identity, ok := resolveStemsIdentity(w, req.ChannelSet)
	if !ok {
		return
	}

	track, err := h.trackRepo.GetByID(r.Context(), trackID)
	if err != nil || track == nil {
		writeLibraryError(w, http.StatusNotFound, "TRACK_NOT_FOUND", "track not found")
		return
	}
	storageKey := ""
	if track.StorageKey.Valid {
		storageKey = strings.TrimSpace(track.StorageKey.String)
	}
	if storageKey == "" {
		writeLibraryError(w, http.StatusUnprocessableEntity, "AUDIO_UNAVAILABLE", "track has no stored audio to separate")
		return
	}
	_ = userCtx

	// The recorded source hash arms the ready-row comparison IN THIS TRIGGER: a
	// completed separation whose source bytes have since been replaced is
	// invalidated and re-requested here rather than reported ready. A status-only
	// GET still sees the old row; a GET with member URLs checks the current hash
	// before signing. An empty hash (not yet recorded or unavailable) disables
	// only the trigger's comparison. The worker fills the hash in from the object
	// it separated. A hash lookup must not block a new separation request.
	sourceFileHash, hashErr := h.trackRepo.GetSourceFileHash(r.Context(), trackID)
	if hashErr != nil {
		// Degrade, but not silently: a lookup that keeps failing permanently
		// disables staleness detection, and that should be visible somewhere.
		log.Printf("Warning: failed to read source file hash for track %d: %v", trackID, hashErr)
		sourceFileHash = ""
	}

	provenance := stemsRequestProvenance(identity)
	row, queued, reason, err := h.stemsRepo.RequestSeparation(r.Context(), trackID, identity, storageKey, sourceFileHash, provenance)
	if err != nil {
		writeLibraryError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to request stem separation")
		return
	}

	jobID := stems.GenerationJobID(trackID, identity.ChannelSet, identity.StemModelVersion, row.Generation)
	response := StemsRequestResponse{
		TrackID:          trackID,
		ChannelSet:       row.ChannelSet,
		StemModelVersion: row.StemModelVersion,
		Status:           row.Status,
		Queued:           queued,
		QueuePosition:    -1,
		Reason:           reason,
	}

	if !queued {
		// Already ready or already in flight. Report the live position when the
		// job is still waiting; the durable row remains the authority either way.
		if position, posErr := h.queue.QueuePosition(r.Context(), jobID); posErr == nil {
			response.QueuePosition = position
		}
		writeLibraryJSON(w, http.StatusOK, response)
		return
	}

	_, _, err = h.queue.Enqueue(r.Context(), stems.EnqueueRequest{
		TrackID:          trackID,
		Generation:       row.Generation,
		ChannelSet:       identity.ChannelSet,
		StemModelVersion: identity.StemModelVersion,
		StorageKey:       storageKey,
		SourceFileHash:   row.SourceFileHash,
	})
	if errors.Is(err, stems.ErrQueueFull) {
		// SQL already accepted this request. Redis is delivery capacity, not
		// admission: recovery will publish it later. Never say rejected (429)
		// when eligible durable work still exists.
		response.Queued = false
		response.Reason = "awaiting_capacity"
		writeLibraryJSON(w, http.StatusAccepted, response)
		return
	}
	if err != nil {
		log.Printf("stems request for track %d accepted durably but delivery failed: %v", trackID, err)
		response.Queued = false
		response.Reason = "awaiting_delivery"
		writeLibraryJSON(w, http.StatusAccepted, response)
		return
	}
	if position, posErr := h.queue.QueuePosition(r.Context(), jobID); posErr == nil {
		response.QueuePosition = position
	}
	writeLibraryJSON(w, http.StatusAccepted, response)
}

// GetStems returns the durable separation state for a track's channel set.
func (h *StemsHandlers) GetStems(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	query, err := url.ParseQuery(r.URL.RawQuery)
	if err != nil {
		// A malformed revision value must not silently become an unscoped read.
		writeLibraryError(w, http.StatusBadRequest, "INVALID_REQUEST", "invalid stems query")
		return
	}
	if revisions, optedIn := query["sourceRevision"]; optedIn {
		h.getStemsForPlaybackRevision(w, r, query, revisions, nil)
		return
	}
	_, trackID, ok := h.authorize(w, r, false)
	if !ok {
		return
	}
	identity, ok := resolveStemsIdentity(w, query.Get("channelSet"))
	if !ok {
		return
	}

	row, err := h.stemsRepo.GetByTrackAndIdentity(r.Context(), trackID, identity)
	if err != nil {
		if errors.Is(err, db.ErrTrackStemsNotFound) {
			writeLibraryError(w, http.StatusNotFound, "STEMS_NOT_FOUND", "track stems not found")
			return
		}
		writeLibraryError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to retrieve track stems")
		return
	}

	response := newStemsStatusResponse(row)
	if query.Get("includeUrls") == "1" {
		if h.storage == nil {
			writeLibraryError(w, http.StatusServiceUnavailable, "SERVICE_DISABLED", "stem member downloads are unavailable")
			return
		}
		if row.Status != db.StemsStatusReady {
			writeLibraryError(w, http.StatusConflict, "STEMS_NOT_READY", "current stem publication is not ready")
			return
		}
		track, err := h.trackRepo.GetByID(r.Context(), trackID)
		if err != nil || track == nil || !track.StorageKey.Valid {
			writeLibraryError(w, http.StatusConflict, "STEMS_SOURCE_CHANGED", "track source unavailable")
			return
		}
		hash, err := h.trackRepo.GetSourceFileHash(r.Context(), trackID)
		if err != nil {
			writeLibraryError(w, http.StatusServiceUnavailable, "STEMS_SOURCE_UNVERIFIED", "cannot verify current source")
			return
		}
		_, members, problem := validateStemPublication(row, trackID, identity, track.StorageKey.String, hash)
		if problem == nil {
			response.MemberDownloads, problem = h.signStemMembers(r.Context(), members)
		}
		if problem != nil {
			problem.write(w)
			return
		}
	}
	if h.queue != nil {
		if position, posErr := h.queue.QueuePosition(r.Context(), stems.GenerationJobID(trackID, identity.ChannelSet, identity.StemModelVersion, row.Generation)); posErr == nil {
			response.QueuePosition = position
		}
	}
	writeLibraryJSON(w, http.StatusOK, response)
}

type stemStatusProblem struct {
	status        int
	code, message string
}

func (p *stemStatusProblem) Error() string { return p.message }
func (p *stemStatusProblem) write(w http.ResponseWriter) {
	writeLibraryError(w, p.status, p.code, p.message)
}

func invalidStemPublication() *stemStatusProblem {
	return &stemStatusProblem{http.StatusConflict, "STEMS_MANIFEST_INVALID", "stem publication requires regeneration or source changed"}
}

func validateStemPublication(row *db.TrackStems, trackID int64, identity db.StemsIdentity, key, hash string) (stems.Manifest, []stems.Member, *stemStatusProblem) {
	var manifest stems.Manifest
	if err := json.Unmarshal(row.PublishedManifestJSON, &manifest); err != nil || hash == "" || manifest.SourceFileHash != row.SourceFileHash || stems.ValidateManifest(&manifest, stems.Request{TrackID: trackID, ChannelSet: identity.ChannelSet, StorageKey: key, Generation: row.Generation, ExpectedSourceFileHash: hash}) != nil {
		return manifest, nil, invalidStemPublication()
	}
	var artifacts stems.Artifacts
	if err := json.Unmarshal(manifest.Artifacts, &artifacts); err != nil {
		return manifest, nil, invalidStemPublication()
	}
	return manifest, artifacts.Objects, nil
}

func (h *StemsHandlers) signStemMembers(ctx context.Context, members []stems.Member) ([]StemMemberDownload, *stemStatusProblem) {
	if problem := h.statStemMembers(ctx, members); problem != nil {
		return nil, problem
	}
	return h.mintStemURLs(ctx, members)
}

func (h *StemsHandlers) statStemMembers(ctx context.Context, members []stems.Member) *stemStatusProblem {
	// Validate all members before signing any. The downloading client checks
	// content digests; object sizes and ETags are not hashes.
	for _, member := range members {
		info, err := h.storage.StatObject(ctx, member.Key)
		if err != nil || info == nil || info.Size != member.Bytes {
			return &stemStatusProblem{http.StatusConflict, "STEMS_MEMBER_UNAVAILABLE", "stem member missing or wrong size"}
		}
	}
	return nil
}

func (h *StemsHandlers) mintStemURLs(ctx context.Context, members []stems.Member) ([]StemMemberDownload, *stemStatusProblem) {
	ttl := 10 * time.Minute
	expires := time.Now().UTC().Add(ttl)
	downloads := make([]StemMemberDownload, 0, len(members))
	for _, member := range members {
		url, err := h.storage.PresignGetObject(ctx, member.Key, ttl)
		if err != nil {
			return nil, &stemStatusProblem{http.StatusServiceUnavailable, "STEMS_DOWNLOAD_UNAVAILABLE", "cannot issue stem download"}
		}
		downloads = append(downloads, StemMemberDownload{Channel: member.Channel, Key: member.Key, SHA256: member.SHA256, Bytes: member.Bytes, URL: url, ExpiresAt: expires})
	}
	return downloads, nil
}

// authorize resolves the caller and enforces library ownership, mirroring the
// analysis/playback handlers: a track outside the caller's library is reported
// as missing rather than forbidden.
func (h *StemsHandlers) authorize(w http.ResponseWriter, r *http.Request, requireQueue bool) (*auth.UserContext, int64, bool) {
	userCtx, trackID, ok := h.stemsCaller(w, r, requireQueue)
	if !ok {
		return nil, 0, false
	}
	inLibrary, err := h.libraryRepo.IsTrackInLibrary(r.Context(), userCtx.UserID, trackID)
	if err != nil {
		writeLibraryError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to verify library membership")
		return nil, 0, false
	}
	if !inLibrary {
		writeLibraryError(w, http.StatusNotFound, "TRACK_NOT_FOUND", "track not found")
		return nil, 0, false
	}
	return userCtx, trackID, true
}

// Resolve the authenticated principal and target without deciding membership.
// The revision path resolves membership with the rendition and publication.
func (h *StemsHandlers) stemsCaller(w http.ResponseWriter, r *http.Request, requireQueue bool) (*auth.UserContext, int64, bool) {
	userCtx := auth.GetUserFromContext(r.Context())
	if userCtx == nil {
		writeLibraryError(w, http.StatusUnauthorized, "UNAUTHORIZED", "user not authenticated")
		return nil, 0, false
	}
	if h == nil || h.stemsRepo == nil || h.trackRepo == nil || h.libraryRepo == nil {
		writeLibraryError(w, http.StatusServiceUnavailable, "SERVICE_DISABLED", "stem separation is unavailable")
		return nil, 0, false
	}
	if requireQueue && h.queue == nil {
		// Preserve the unavailable route's refusal, before reading membership or
		// creating durable work that has no consumer.
		writeLibraryError(w, http.StatusServiceUnavailable, "SERVICE_DISABLED", "Stem separation is unavailable")
		return nil, 0, false
	}
	trackID, err := strconv.ParseInt(r.PathValue("track_id"), 10, 64)
	if err != nil || trackID <= 0 {
		writeLibraryError(w, http.StatusBadRequest, "INVALID_REQUEST", "invalid track_id format")
		return nil, 0, false
	}
	return userCtx, trackID, true
}

// resolveStemsIdentity defaults an absent channel set and rejects unknown ones.
// An unknown set must never fall back to the default: that would silently
// produce a different artifact class than the client asked for.
func resolveStemsIdentity(w http.ResponseWriter, requested string) (db.StemsIdentity, bool) {
	channelSet := strings.TrimSpace(requested)
	if channelSet == "" {
		channelSet = stems.DefaultChannelSet
	}
	if !stems.IsKnownChannelSet(channelSet) {
		writeLibraryError(w, http.StatusUnprocessableEntity, "UNKNOWN_CHANNEL_SET", "unsupported channel set")
		return db.StemsIdentity{}, false
	}
	stemModelVersion, ok := stems.StemModelVersionFor(channelSet)
	if !ok {
		writeLibraryError(w, http.StatusUnprocessableEntity, "UNKNOWN_CHANNEL_SET", "unsupported channel set")
		return db.StemsIdentity{}, false
	}
	return db.StemsIdentity{ChannelSet: channelSet, StemModelVersion: stemModelVersion}, true
}

func decodeStemsRequest(w http.ResponseWriter, r *http.Request) (StemsRequest, error) {
	var req StemsRequest
	if r.Body == nil {
		return req, nil
	}
	r.Body = http.MaxBytesReader(w, r.Body, maxStemsRequestBytes)
	decoder := json.NewDecoder(r.Body)
	decoder.DisallowUnknownFields()
	err := decoder.Decode(&req)
	if errors.Is(err, io.EOF) {
		return StemsRequest{}, nil
	}
	if err != nil {
		return req, err
	}
	if err := decoder.Decode(new(any)); err != io.EOF {
		return req, errors.New("trailing stems request payload")
	}
	return req, nil
}

// stemsRequestProvenance stamps the worker identity this build expects, so a
// result produced by a different worker version is refused at StoreResult.
func stemsRequestProvenance(identity db.StemsIdentity) json.RawMessage {
	provenance, err := json.Marshal(map[string]any{
		"expected_worker":         stems.WorkerName,
		"expected_worker_version": stems.WorkerVersion,
		"channel_set":             identity.ChannelSet,
		"trigger":                 "api_request",
	})
	if err != nil {
		return json.RawMessage(`{}`)
	}
	return provenance
}

func newStemsStatusResponse(row *db.TrackStems) StemsStatusResponse {
	response := StemsStatusResponse{
		Generation:        row.Generation,
		PublishedManifest: row.PublishedManifestJSON,
		TrackID:           row.TrackID,
		ChannelSet:        row.ChannelSet,
		StemModelVersion:  row.StemModelVersion,
		SchemaVersion:     row.SchemaVersion,
		Status:            row.Status,
		SourceFileHash:    row.SourceFileHash,
		Artifacts:         row.ArtifactsJSON,
		Provenance:        row.ProvenanceJSON,
		RequestedAt:       row.RequestedAt.UTC().Format(time.RFC3339Nano),
		UpdatedAt:         row.UpdatedAt.UTC().Format(time.RFC3339Nano),
		QueuePosition:     -1,
	}
	if row.Error.Valid {
		response.Error = row.Error.String
	}
	if row.StartedAt.Valid {
		response.StartedAt = row.StartedAt.Time.UTC().Format(time.RFC3339Nano)
	}
	if row.CompletedAt.Valid {
		response.CompletedAt = row.CompletedAt.Time.UTC().Format(time.RFC3339Nano)
	}
	return response
}
