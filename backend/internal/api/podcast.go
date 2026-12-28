package api

import (
	"context"
	"errors"
	"io"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/openmusicplayer/backend/internal/podcast"
)

const (
	podcastSearchPattern = "GET /api/v1/discovery/podcasts"
	podcastAudioPattern  = podcastSearchPattern + "/{episode}/audio"
	podcastArtPattern    = podcastSearchPattern + "/{episode}/artwork"
)

var episodeID = regexp.MustCompile(`^[0-9a-f]{64}$`)

type podcastCatalog interface {
	Enabled() bool
	Page(query string, now time.Time, offset, limit int) podcast.Page
	Transfer(ctx context.Context, id string, artwork bool, send func(string, int64, io.Reader) error) error
}

func (r *Router) registerPodcasts(service podcastCatalog) {
	if service == nil {
		service = &podcast.Service{}
	}
	for _, pattern := range []string{podcastSearchPattern, podcastAudioPattern, podcastArtPattern} {
		handler := r.withAuth(func(w http.ResponseWriter, req *http.Request) {
			bad := func() { writeLibraryError(w, 400, "INVALID_REQUEST", "invalid podcast request") }
			if req.Method != http.MethodGet || req.URL.RawPath != "" || req.URL.ForceQuery || len(req.URL.RawQuery) > 4096 || req.ContentLength != 0 {
				bad()
				return
			}
			if pattern == podcastSearchPattern {
				args, err := catalogQuery(req, "q", "offset", "limit")
				q := args.Get("q")
				if err != nil || !utf8.ValidString(q) || utf8.RuneCountInString(q) > 160 || strings.IndexFunc(q, unicode.IsControl) >= 0 {
					bad()
					return
				}
				offset, limit := 0, 20
				for key, dst := range map[string]*int{"offset": &offset, "limit": &limit} {
					if value := args.Get(key); value != "" {
						n, err := strconv.Atoi(value)
						if err != nil || strconv.Itoa(n) != value || n < 0 {
							bad()
							return
						}
						*dst = n
					}
				}
				if offset > 100_000 || limit < 1 || limit > 50 {
					bad()
					return
				}
				writeLibraryJSON(w, http.StatusOK, service.Page(strings.TrimSpace(q), time.Now(), offset, limit))
				return
			}
			id := req.PathValue("episode")
			if !episodeID.MatchString(id) || req.URL.RawQuery != "" || req.Header.Get("Range") != "" {
				bad()
				return
			}
			podcastMedia(w, req, service, id, pattern == podcastArtPattern)
		})
		r.mux.HandleFunc(pattern, func(w http.ResponseWriter, req *http.Request) {
			w.Header().Set("Cache-Control", "private, no-store")
			// Bound draining a rejected body only. On a bodyless HTTP/1 GET the
			// server's background disconnect reader shares the request lifetime.
			if req.ContentLength != 0 {
				_ = http.NewResponseController(w).SetReadDeadline(time.Now().Add(3 * time.Second))
			}
			handler(w, req)
		})
	}
}

func podcastMedia(w http.ResponseWriter, req *http.Request, service podcastCatalog, id string, artwork bool) {
	budget := 30 * time.Minute
	if artwork {
		budget = 20 * time.Second
	}
	ctx, cancel := context.WithTimeout(req.Context(), budget)
	defer cancel()
	started := false
	err := service.Transfer(ctx, id, artwork, func(kind string, size int64, body io.Reader) error {
		deadline, _ := ctx.Deadline()
		_ = http.NewResponseController(w).SetWriteDeadline(deadline)
		h := w.Header()
		h.Set("Content-Type", kind)
		h.Set("Content-Length", strconv.FormatInt(size, 10))
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("X-SoundQ-Episode-Id", id)
		if !artwork {
			h.Set("Content-Disposition", "attachment")
		}
		started = true
		w.WriteHeader(http.StatusOK)
		_, err := io.CopyN(w, body, size)
		return err
	})
	if started {
		// A short response must stay short. Appending JSON could make it look complete.
		return
	}
	switch {
	case errors.Is(err, podcast.ErrMissing):
		writeLibraryError(w, 404, "NOT_FOUND", "episode unavailable")
	case errors.Is(err, podcast.ErrBusy):
		writeLibraryError(w, 429, "BUSY", "podcast transfers busy")
	default:
		writeLibraryError(w, 502, "PODCAST_UNAVAILABLE", "publisher unavailable")
	}
}
