package api

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"slices"
	"sync"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/radio"
	"github.com/openmusicplayer/backend/internal/storage"
)

const (
	radioMaxRequestBytes = 4096
	radioBodyTimeout     = 2 * time.Second
	radioRequestTimeout  = 4 * time.Second // Repository and storage, after body intake.
	radioProbeWorkers    = 8
	radioRequestSlots    = 4
)

const radioRecommendationsPath = "/api/v1/radio/recommendations"

type radioCandidateReader interface {
	RadioCandidates(context.Context, uuid.UUID, radio.Request) ([]radio.Seed, []radio.Candidate, error)
	CurrentRadioCandidates(context.Context, uuid.UUID, []radio.Match) (map[int64]bool, error)
}

type radioObjectReader interface {
	StatObject(context.Context, string) (*storage.ObjectInfo, error)
}

// RadioHandlers recommends ordinary owned tracks without granting media access.
type RadioHandlers struct {
	library radioCandidateReader
	objects radioObjectReader
	slots   chan struct{}
}

func NewRadioHandlers(library radioCandidateReader, objects radioObjectReader) *RadioHandlers {
	return &RadioHandlers{library: library, objects: objects, slots: make(chan struct{}, radioRequestSlots)}
}

type radioRecommendation struct {
	Track  TrackResponse `json:"track"`
	Reason radio.Reason  `json:"reason"`
	BPM    float64       `json:"bpm,omitempty"`
}

type radioResponse struct {
	AlgorithmVersion string                `json:"algorithmVersion"`
	Recommendations  []radioRecommendation `json:"recommendations"`
}

// endpoint owns only radio body intake, including native HTTP/1 cleanup after
// early auth, capacity, or parse refusals. It never changes server defaults.
func (h *RadioHandlers) endpoint(authenticate func(http.HandlerFunc) http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "private, no-store")
		finishRead := func() error { return nil }
		if r.Body != nil && r.Body != http.NoBody {
			controller := http.NewResponseController(w)
			http1 := r.ProtoMajor == 1
			previousConnection := w.Header().Values("Connection")
			if http1 {
				// Prevent net/http's pre-response drain of rejected bodies.
				w.Header().Set("Connection", "close")
			}
			if err := controller.SetReadDeadline(time.Now().Add(radioBodyTimeout)); err != nil {
				writeRadioUnavailable(w)
				return // do not read without an enforceable deadline
			}
			complete := false
			defer func() {
				if http1 && !complete {
					// finishRequest still closes/drains the body after the response.
					// Interrupt that read; if advancing fails, the original bound remains.
					_ = controller.SetReadDeadline(time.Now())
				}
			}()
			finishRead = func() error {
				if err := controller.SetReadDeadline(time.Time{}); err != nil {
					return err
				}
				complete = true
				if http1 {
					if len(previousConnection) == 0 {
						w.Header().Del("Connection")
					} else {
						w.Header()["Connection"] = previousConnection
					}
				}
				return nil
			}
		}
		authenticate(func(w http.ResponseWriter, r *http.Request) { h.recommend(w, r, finishRead) })(w, r)
	}
}

func (h *RadioHandlers) recommend(w http.ResponseWriter, r *http.Request, finishRead func() error) {
	user := auth.GetUserFromContext(r.Context())
	if user == nil || user.UserID == uuid.Nil {
		writeErrorResponse(w, http.StatusUnauthorized, "UNAUTHORIZED", "user not authenticated")
		return
	}
	if r.ContentLength > radioMaxRequestBytes {
		writeInvalidRadioRequest(w)
		return
	}
	select {
	case h.slots <- struct{}{}:
		defer func() { <-h.slots }()
	default:
		writeRadioUnavailable(w)
		return
	}
	request, err := decodeRadioRequest(http.MaxBytesReader(w, r.Body, radioMaxRequestBytes))
	if err != nil || r.Context().Err() != nil {
		writeInvalidRadioRequest(w)
		return
	}
	// decodeRadioRequest only succeeds after reading the actual body EOF.
	// No connection deadline survives into ranking or a subsequent request.
	if err := finishRead(); err != nil {
		writeRadioUnavailable(w)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), radioRequestTimeout)
	defer cancel()
	matches, err := h.readMatches(ctx, user.UserID, request)
	if err != nil {
		writeRadioUnavailable(w)
		return
	}
	out := radioResponse{AlgorithmVersion: request.Version(), Recommendations: make([]radioRecommendation, 0, len(matches))}
	for _, match := range matches {
		c := match.Candidate
		row := radioRecommendation{Reason: match.Reason, Track: TrackResponse{
			ID: c.ID, Title: c.Title, Artist: c.Artist, Album: c.Album, DurationMs: c.DurationMs,
		}}
		if request.Mode() == radio.Mix {
			row.BPM = c.Features.BPM
		}
		out.Recommendations = append(out.Recommendations, row)
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(out)
}

func writeInvalidRadioRequest(w http.ResponseWriter) {
	writeErrorResponse(w, http.StatusBadRequest, "INVALID_REQUEST", "invalid radio recommendation request")
}

func writeRadioUnavailable(w http.ResponseWriter) {
	writeErrorResponse(w, http.StatusServiceUnavailable, "RADIO_UNAVAILABLE", "radio recommendations are unavailable")
}

func (h *RadioHandlers) readMatches(ctx context.Context, user uuid.UUID, request radio.Request) ([]radio.Match, error) {
	seeds, candidates, err := h.library.RadioCandidates(ctx, user, request)
	if err != nil {
		return nil, err
	}
	return h.currentMatches(ctx, user, request.Matches(seeds, candidates), request.Limit())
}

func (h *RadioHandlers) currentMatches(ctx context.Context, user uuid.UUID, matches []radio.Match, limit int) ([]radio.Match, error) {
	checked, err := h.checkAudio(ctx, matches)
	if err != nil || len(checked) == 0 {
		return checked, err
	}
	current, err := h.library.CurrentRadioCandidates(ctx, user, checked)
	if err != nil {
		return nil, err
	}
	checked = slices.DeleteFunc(checked, func(m radio.Match) bool { return !current[m.Candidate.ID] })
	return radio.Rank(checked, limit), ctx.Err()
}

// Check every positive match within the fixed probe budget, then rank only
// present audio. Completion order cannot change admission or ties.
func (h *RadioHandlers) checkAudio(ctx context.Context, matches []radio.Match) ([]radio.Match, error) {
	work, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	present := make([]bool, len(matches))
	var workers sync.WaitGroup
	n := min(radioProbeWorkers, len(matches))
	for worker := range n {
		workers.Go(func() {
			for i := worker; i < len(matches) && work.Err() == nil; i += n {
				info, err := h.objects.StatObject(work, matches[i].Candidate.StorageKey)
				switch {
				case storage.IsObjectNotFound(err):
				case err != nil:
					cancel(err)
				case info != nil && info.Size > 0:
					present[i] = true
				}
			}
		})
	}
	workers.Wait()
	if err := context.Cause(work); err != nil {
		return nil, err
	}
	confirmed := matches[:0]
	for i, match := range matches {
		if present[i] {
			confirmed = append(confirmed, match)
		}
	}
	return confirmed, nil
}

// Parse one object with exact field names. Reject duplicate fields so a second
// array cannot silently remove a queue exclusion or hide an over-budget input.
func decodeRadioRequest(body io.Reader) (radio.Request, error) {
	d := json.NewDecoder(body)
	if start, err := d.Token(); err != nil || start != json.Delim('{') {
		return radio.Request{}, radio.ErrInvalidRequest
	}
	var seeds, excludes []int64
	limit := radio.DefaultLimit
	var mode radio.Mode
	var mixBPM float64
	seen := make(map[string]bool, 5)
	for d.More() {
		token, err := d.Token()
		name, ok := token.(string)
		if err != nil || !ok || seen[name] {
			return radio.Request{}, radio.ErrInvalidRequest
		}
		seen[name] = true
		switch name {
		case "mixBpm":
			if err := d.Decode(&mixBPM); err != nil {
				return radio.Request{}, radio.ErrInvalidRequest
			}
		case "mode":
			if err := d.Decode(&mode); err != nil {
				return radio.Request{}, radio.ErrInvalidRequest
			}
		case "seedTrackIds":
			if err := d.Decode(&seeds); err != nil || seeds == nil {
				return radio.Request{}, radio.ErrInvalidRequest
			}
		case "excludeTrackIds":
			if err := d.Decode(&excludes); err != nil || excludes == nil {
				return radio.Request{}, radio.ErrInvalidRequest
			}
		case "limit":
			limit = 0 // JSON null leaves it zero; only omission chooses the default.
			if err := d.Decode(&limit); err != nil {
				return radio.Request{}, radio.ErrInvalidRequest
			}
		default:
			return radio.Request{}, radio.ErrInvalidRequest
		}
	}
	if end, err := d.Token(); err != nil || end != json.Delim('}') {
		return radio.Request{}, radio.ErrInvalidRequest
	}
	if _, err := d.Token(); !errors.Is(err, io.EOF) {
		return radio.Request{}, radio.ErrInvalidRequest
	}
	if seen["mode"] {
		r, err := radio.NewModeRequest(seeds, excludes, limit, mode)
		if err == nil && seen["mixBpm"] {
			return r.WithMixBPM(mixBPM)
		}
		return r, err
	}
	if seen["mixBpm"] {
		return radio.Request{}, radio.ErrInvalidRequest
	}
	return radio.NewRequest(seeds, excludes, limit)
}
