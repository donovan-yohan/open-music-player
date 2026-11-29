package api

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/analyzer"
	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/db"
)

const (
	playAlongReadBudget  = 10 * time.Second
	playAlongChordBudget = 110 * time.Second
)

// PlayAlongLyricResult is an ephemeral normalized cue document. Chords have
// their own durable lifecycle; polling that lane never resolves lyrics again.
type PlayAlongLyricResult struct {
	Status string          `json:"status"`
	Cues   json.RawMessage `json:"cues,omitempty"`
}

type playAlongChordResult struct {
	Status string          `json:"status"`
	Chart  json.RawMessage `json:"chart,omitempty"`
}

type playAlongResponse struct {
	TrackID        int64                `json:"track_id"`
	SourceRevision string               `json:"source_revision"`
	LyricRevision  string               `json:"lyric_revision"`
	DurationMS     int                  `json:"duration_ms"`
	Lyrics         PlayAlongLyricResult `json:"lyrics"`
	Chords         playAlongChordResult `json:"chords"`
}

type PlayAlongConfig struct {
	Repository    *db.PlayAlongRepository
	ResolveLyrics func(context.Context, db.PlayAlongSource) PlayAlongLyricResult
	AnalyzeChords func(context.Context, db.PlayAlongSource) (json.RawMessage, error)
}

type PlayAlongHandlers struct {
	PlayAlongConfig
	ctx        context.Context
	cancel     context.CancelFunc
	lyricSlots chan struct{}
	chordSlots chan struct{}
	mu         sync.Mutex
	closing    bool
	jobs       sync.WaitGroup
}

func NewPlayAlongHandlers(ctx context.Context, cfg PlayAlongConfig) *PlayAlongHandlers {
	ctx, cancel := context.WithCancel(ctx)
	return &PlayAlongHandlers{
		PlayAlongConfig: cfg,
		ctx:             ctx, cancel: cancel,
		lyricSlots: make(chan struct{}, 2), chordSlots: make(chan struct{}, 1),
	}
}

// Close is called before the server closes its database. Pending requests may
// not allocate a new worker after retirement has started.
func (h *PlayAlongHandlers) Close() {
	h.mu.Lock()
	h.closing = true
	h.cancel()
	h.mu.Unlock()
	h.jobs.Wait()
}

func playAlongError(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, db.ErrTrackNotFound):
		writeLibraryError(w, http.StatusNotFound, "TRACK_NOT_FOUND", "track not found")
	case errors.Is(err, db.ErrPlayAlongSourceChanged):
		writeLibraryError(w, http.StatusConflict, "SOURCE_CHANGED", "the selected audio changed")
	default:
		writeLibraryError(w, http.StatusServiceUnavailable, "PLAY_ALONG_UNAVAILABLE", "play along is temporarily unavailable")
	}
}

func playAlongAccount(w http.ResponseWriter, r *http.Request) (uuid.UUID, int64, bool) {
	w.Header().Set("Cache-Control", "private, no-store")
	u := auth.GetUserFromContext(r.Context())
	if u == nil {
		writeLibraryError(w, http.StatusUnauthorized, "UNAUTHORIZED", "user not authenticated")
		return uuid.Nil, 0, false
	}
	id, err := strconv.ParseInt(r.PathValue("track_id"), 10, 64)
	if err != nil || id <= 0 {
		writeLibraryError(w, http.StatusBadRequest, "INVALID_REQUEST", "invalid track_id format")
		return uuid.Nil, 0, false
	}
	return u.UserID, id, true
}

func (h *PlayAlongHandlers) get(w http.ResponseWriter, r *http.Request) {
	user, id, ok := playAlongAccount(w, r)
	if !ok {
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), playAlongReadBudget)
	defer cancel()
	source, chord, err := h.Repository.Get(ctx, user, id)
	if err != nil {
		playAlongError(w, err)
		return
	}
	lyric := PlayAlongLyricResult{Status: "not_requested"}
	lyricsEnabled := h.ResolveLyrics != nil
	lyricRevision := source.LyricRevision(lyricsEnabled)
	query := r.URL.Query()
	if !lyricsEnabled || !source.PublicLyricLookupEligible() {
		lyric.Status = "unavailable"
	} else if query.Get("lyrics") == "resolve" {
		if query.Get("source_revision") != source.Revision() {
			playAlongError(w, db.ErrPlayAlongSourceChanged)
			return
		}
		select {
		case h.lyricSlots <- struct{}{}:
			func() {
				defer func() { <-h.lyricSlots }()
				lookupCtx, stop := context.WithTimeout(ctx, 7500*time.Millisecond)
				defer stop()
				lyric = h.ResolveLyrics(lookupCtx, source)
			}()
			current, latestChord, err := h.Repository.Get(ctx, user, id)
			if err != nil {
				playAlongError(w, err)
				return
			}
			if current.Revision() != source.Revision() {
				playAlongError(w, db.ErrPlayAlongSourceChanged)
				return
			}
			if currentRevision := current.LyricRevision(lyricsEnabled); currentRevision != lyricRevision {
				lyricRevision = currentRevision
				lyric = PlayAlongLyricResult{Status: "retryable"}
				if !current.PublicLyricLookupEligible() {
					lyric.Status = "unavailable"
				}
			}
			source, chord = current, latestChord
		default:
			lyric.Status = "retryable"
		}
	}
	writePlayAlong(w, http.StatusOK, playAlongResponse{
		TrackID: id, SourceRevision: source.Revision(), LyricRevision: lyricRevision, DurationMS: source.TimelineDurationMS(),
		Lyrics: lyric, Chords: h.chordResult(source, chord),
	})
}

// PlayAlongChordRequest is the same committed input for the admission check
// and the authenticated worker call. Playback revision is a separate check:
// the worker allows unknown byte proof, but this lane requires custody.
func PlayAlongChordRequest(source db.PlayAlongSource) analyzer.ChordRequest {
	return analyzer.ChordRequest{
		StorageKey: source.StorageKey, DurationMS: source.TimelineDurationMS(), SourceSHA256: source.SHA256, SourceBytes: source.Size,
	}
}

const playAlongChordUnavailable = "unavailable"

func (h *PlayAlongHandlers) chordResult(source db.PlayAlongSource, chord db.PlayAlongChord) playAlongChordResult {
	// Ready charts already passed the worker and are bound to this revision.
	if chord.State != db.PlayAlongChordReady && (h.AnalyzeChords == nil || source.Revision() == "" || PlayAlongChordRequest(source).Validate() != nil) {
		return playAlongChordResult{Status: playAlongChordUnavailable}
	}
	return playAlongChordResult{Status: string(chord.State), Chart: chord.Chart}
}

func writePlayAlong(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(value)
}

func (h *PlayAlongHandlers) requestChords(w http.ResponseWriter, r *http.Request) {
	user, id, ok := playAlongAccount(w, r)
	if !ok {
		return
	}
	var req struct {
		SourceRevision string `json:"source_revision"`
	}
	reader := http.NewResponseController(w)
	_ = reader.SetReadDeadline(time.Now().Add(3 * time.Second))
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 512))
	decoder.DisallowUnknownFields()
	bodyErr := decoder.Decode(&req)
	if bodyErr == nil && decoder.Decode(new(any)) != io.EOF {
		bodyErr = errors.New("unexpected trailing request data")
	}
	_ = reader.SetReadDeadline(time.Time{})
	_, hexErr := hex.DecodeString(req.SourceRevision)
	if bodyErr != nil || hexErr != nil || len(req.SourceRevision) != 64 || req.SourceRevision != strings.ToLower(req.SourceRevision) {
		writeLibraryError(w, http.StatusBadRequest, "INVALID_REQUEST", "a source_revision from the Play Along read is required")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 4*time.Second)
	defer cancel()
	source, chord, err := h.Repository.Get(ctx, user, id)
	if err != nil {
		playAlongError(w, err)
		return
	}
	if req.SourceRevision != source.Revision() {
		playAlongError(w, db.ErrPlayAlongSourceChanged)
		return
	}
	result := h.chordResult(source, chord)
	switch result.Status {
	case string(db.PlayAlongChordReady), playAlongChordUnavailable:
		writePlayAlong(w, http.StatusOK, result)
		return
	case string(db.PlayAlongChordPending):
		writePlayAlong(w, http.StatusAccepted, result)
		return
	}
	if !h.reserve() {
		w.Header().Set("Retry-After", "3")
		writeLibraryError(w, http.StatusServiceUnavailable, "CHORD_WORKER_BUSY", "chord analysis is temporarily busy")
		return
	}
	claim, err := h.Repository.Claim(ctx, user, source)
	if err != nil || claim == uuid.Nil {
		h.release()
		if err != nil {
			playAlongError(w, err)
			return
		}
		current, latest, err := h.Repository.Get(ctx, user, id)
		if err != nil {
			playAlongError(w, err)
			return
		}
		if current.Revision() != req.SourceRevision {
			playAlongError(w, db.ErrPlayAlongSourceChanged)
			return
		}
		status := http.StatusOK
		result := h.chordResult(current, latest)
		if result.Status == string(db.PlayAlongChordPending) {
			status = http.StatusAccepted
		}
		writePlayAlong(w, status, result)
		return
	}
	go h.generate(user, source, claim)
	writePlayAlong(w, http.StatusAccepted, playAlongChordResult{Status: string(db.PlayAlongChordPending)})
}

func (h *PlayAlongHandlers) reserve() bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.closing || h.ctx.Err() != nil {
		return false
	}
	select {
	case h.chordSlots <- struct{}{}:
		h.jobs.Add(1)
		return true
	default:
		return false
	}
}

func (h *PlayAlongHandlers) release() {
	<-h.chordSlots
	h.jobs.Done()
}

func (h *PlayAlongHandlers) generate(user uuid.UUID, source db.PlayAlongSource, claim uuid.UUID) {
	defer h.release()
	ctx, cancel := context.WithTimeout(h.ctx, playAlongChordBudget)
	defer cancel()
	chart, err := h.AnalyzeChords(ctx, source)
	if err == nil && ctx.Err() == nil {
		err = h.Repository.Finish(ctx, user, source, claim, chart)
		if err == nil {
			return
		}
	}
	// Release a failed claim even when worker I/O timed out. This is bounded and
	// carries no result. A crash before cleanup is recovered by the claim lease.
	settle, stop := context.WithTimeout(context.WithoutCancel(h.ctx), 3*time.Second)
	defer stop()
	_ = h.Repository.Fail(settle, source, claim)
}
