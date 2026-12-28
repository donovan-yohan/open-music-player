package api

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/golang-jwt/jwt/v5"
	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/podcast"
)

func podcastTestRouter(t *testing.T, feeds podcastCatalog) (http.Handler, string) {
	t.Helper()
	const key = "test-only-podcast-auth"
	a := auth.NewService(nil, nil, key)
	token, err := jwt.NewWithClaims(jwt.SigningMethodHS256, auth.Claims{
		UserID:           uuid.NewString(),
		RegisteredClaims: jwt.RegisteredClaims{ExpiresAt: jwt.NewNumericDate(time.Now().Add(time.Minute))},
	}).SignedString([]byte(key))
	if err != nil {
		t.Fatal(err)
	}
	return NewRouterWithConfig(&RouterConfig{AuthService: a, AuthHandlers: auth.NewHandlers(a), Podcasts: feeds, ResponseTransforms: true}), token
}

func TestPodcastAdvertisementIsAuthenticatedAndIndependentOfCatalogReadiness(t *testing.T) {
	service, err := podcast.Configure(`[{"type":"rss","id":"show","url":"https://pod.example.org/rss"}]`, time.UTC)
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		feeds podcastCatalog
		auth  bool
		want  string
	}{
		{nil, true, ""}, {(*podcast.Service)(nil), true, ""}, {service, false, ""}, {service, true, "rss"},
	} {
		handler, token := podcastTestRouter(t, tc.feeds)
		for _, path := range []string{"/catalog/releases", "/catalog/search?q=night"} {
			req := httptest.NewRequest(http.MethodGet, "/api/v1"+path, nil)
			req.Header.Set("Origin", "http://127.0.0.1:18145")
			if tc.auth {
				req.Header.Set("Authorization", "Bearer "+token)
			}
			w := httptest.NewRecorder()
			handler.ServeHTTP(w, req)
			if tc.want != "" && !strings.Contains(strings.Join(w.Header().Values("Access-Control-Expose-Headers"), ","), "X-SoundQ-Sources") {
				t.Fatal("a permitted browser origin cannot read the source advertisement")
			}
			if got := w.Header().Get("X-SoundQ-Sources"); got != tc.want {
				t.Fatalf("%s: got %q, want %q", path, got, tc.want)
			}
		}
	}
}

func TestPodcastRoutesWithoutSources(t *testing.T) {
	handler, token := podcastTestRouter(t, nil)
	id := strings.Repeat("a", 64)
	for path, want := range map[string]int{
		"":                              http.StatusOK,
		"?q=June":                       http.StatusOK,
		"?url=https://example.org/feed": http.StatusBadRequest,
		"?q=x&q=y":                      http.StatusBadRequest,
		"?limit=99999":                  http.StatusBadRequest,
		"?offset=-1":                    http.StatusBadRequest,
		"/" + id + "/audio":             http.StatusNotFound,
		"/" + id + "/artwork":           http.StatusNotFound,
		"/" + id + "/audio?url=https://example.org/": http.StatusBadRequest,
	} {
		t.Run(path, func(t *testing.T) {
			req := httptest.NewRequest(http.MethodGet, "/api/v1/discovery/podcasts"+path, nil)
			w := httptest.NewRecorder()
			handler.ServeHTTP(w, req)
			if w.Code != 401 {
				t.Fatalf("unauthenticated: got %d, want 401", w.Code)
			}
			w = httptest.NewRecorder()
			req.Header.Set("Authorization", "Bearer "+token)
			handler.ServeHTTP(w, req)
			if w.Code != want {
				t.Fatalf("status %d, want %d", w.Code, want)
			}
			if want == http.StatusOK {
				var page struct {
					Enabled *bool
					Results []json.RawMessage
				}
				if err := json.Unmarshal(w.Body.Bytes(), &page); err != nil || page.Enabled == nil || *page.Enabled || page.Results == nil || len(page.Results) != 0 {
					t.Fatal("expected a disabled empty page")
				}
			}
		})
	}
}

type fixtureEpisodes struct {
	*podcast.Service
	id    string
	data  []byte
	short bool
}

func (f fixtureEpisodes) Transfer(ctx context.Context, id string, art bool, send func(string, int64, io.Reader) error) error {
	if id != f.id {
		return podcast.ErrMissing
	}
	typ := "audio/mpeg"
	if art {
		typ = "image/png"
	}
	size := int64(len(f.data))
	if f.short {
		size++
	}
	return send(typ, size, bytes.NewReader(f.data))
}

type slowEpisode struct{ *podcast.Service }

func (slowEpisode) Transfer(ctx context.Context, _ string, _ bool, send func(string, int64, io.Reader) error) error {
	// Give the server time to expire any short intake deadline on its HTTP/1
	// background disconnect reader. No request body was sent or is expected.
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(3250 * time.Millisecond):
		return send("audio/mpeg", 4, strings.NewReader("done"))
	}
}

func TestPodcastPublisherCanOutliveRequestIntake(t *testing.T) {
	handler, token := podcastTestRouter(t, slowEpisode{})
	srv := httptest.NewServer(handler)
	defer srv.Close()
	req, err := http.NewRequestWithContext(t.Context(), http.MethodGet,
		srv.URL+"/api/v1/discovery/podcasts/"+strings.Repeat("c", 64)+"/audio", nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer "+token)
	res, err := srv.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	b, err := io.ReadAll(res.Body)
	if err != nil || res.StatusCode != http.StatusOK || string(b) != "done" {
		t.Fatalf("slow publisher: status %d, %d bytes, %v", res.StatusCode, len(b), err)
	}
}

func TestPodcastMediaSurvivesAuthenticatedResponseTransforms(t *testing.T) {
	const base = "/api/v1/discovery/podcasts/"
	for _, media := range []string{"audio", "artwork"} {
		for _, short := range []bool{false, true} {
			f := fixtureEpisodes{id: strings.Repeat("2", 64), data: bytes.Repeat([]byte("fixture"), 10000), short: short}
			handler, token := podcastTestRouter(t, f)
			srv := httptest.NewServer(handler)
			t.Cleanup(srv.Close)
			req, err := http.NewRequestWithContext(t.Context(), http.MethodGet, srv.URL+base+f.id+"/"+media, nil)
			if err != nil {
				t.Fatal(err)
			}
			req.Header.Set("Accept-Encoding", "gzip")
			req.Header.Set("Authorization", "Bearer "+token)
			res, err := srv.Client().Do(req)
			if err != nil {
				t.Fatal(err)
			}
			b, readErr := io.ReadAll(res.Body)
			res.Body.Close()
			h := res.Header
			if res.StatusCode != 200 || h.Get("Content-Encoding") != "" || h.Get("ETag") != "" ||
				h.Get("Cache-Control") != "private, no-store" || h.Get("X-SoundQ-Episode-Id") != f.id ||
				(h.Get("Content-Disposition") == "attachment") != (media == "audio") || !bytes.Equal(b, f.data) {
				t.Fatalf("altered %s response, status=%d, body length=%d", media, res.StatusCode, len(b))
			}
			if (readErr != nil) != short || (res.ContentLength == int64(len(b))) == short {
				t.Fatalf("%s short=%t, read error=%v, advertised length=%d", media, short, readErr, res.ContentLength)
			}
		}
	}
}
