package api

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/storage"
)

type durationReadFunc func([]byte) (int, error)

func (f durationReadFunc) Read(p []byte) (int, error) { return f(p) }

func TestPlaybackWAVDurationTerminalRead(t *testing.T) {
	wav := playbackFixtureWAV(64, 2)
	for _, tc := range []struct {
		name string
		err  error
		ms   int64
	}{
		{name: "EOF with final bytes", err: io.EOF, ms: 2},
		{name: "read failure with final bytes", err: io.ErrUnexpectedEOF},
	} {
		t.Run(tc.name, func(t *testing.T) {
			b := bytes.NewReader(wav)
			reader := durationReadFunc(func(p []byte) (int, error) {
				n, err := b.Read(p)
				if n > 0 && b.Len() == 0 {
					return n, tc.err
				}
				return n, err
			})
			if got := proveWAVDuration(reader, playbackFixtureDigest(wav), int64(len(wav))); got != tc.ms {
				t.Fatalf("duration = %d, want %d", got, tc.ms)
			}
		})
	}
}

const durationTestKey = "download-source/v1/2259683e-10ce-4047-bf3f-21957b4508e4.wav"

func durationTestRoute(store playbackURLStorage, wav []byte) (*PlaybackHandlers, http.Handler) {
	track := &db.Track{ID: 42, StorageKey: sql.NullString{String: durationTestKey, Valid: true},
		FileSizeBytes: sql.NullInt64{Int64: int64(len(wav)), Valid: true}, StoredSourceSHA256: playbackFixtureDigest(wav)}
	h := NewPlaybackHandlers(&fakePlaybackTrackRepo{tracks: map[int64]*db.Track{42: track}},
		&fakePlaybackLibraryRepo{allowed: map[int64]bool{42: true}}, store)
	return h, NewRouterWithConfig(&RouterConfig{AuthHandlers: auth.NewHandlers(nil),
		AuthService: auth.NewService(nil, nil, stemsRouteTestSecret), PlaybackHandlers: h})
}

func durationTestRequest(t *testing.T, query string) *http.Request {
	t.Helper()
	return stemRevisionRequest(t, http.MethodPost, "/api/v1/playback/urls"+query, `{"trackIds":[42]}`,
		uuid.MustParse("11111111-1111-1111-1111-111111111111"))
}

func awaitDurationSignal(t *testing.T, signal <-chan struct{}, phase string) {
	t.Helper()
	select {
	case <-signal:
	case <-time.After(3 * time.Second):
		t.Fatalf("did not reach %s", phase)
	}
}

type durationResponseRecorder struct {
	*httptest.ResponseRecorder
	published atomic.Bool
}

func (r *durationResponseRecorder) WriteHeader(status int) {
	r.published.Store(true)
	r.ResponseRecorder.WriteHeader(status)
}

func (r *durationResponseRecorder) Write(p []byte) (int, error) {
	r.published.Store(true)
	return r.ResponseRecorder.Write(p)
}

func TestPlaybackURLSourceDurationWaitsForEOFAndClose(t *testing.T) {
	for _, tc := range []struct {
		name, cancelAt string
		ms             int64
	}{
		{name: "completed", ms: 2},
		{name: "canceled while waiting for EOF", cancelAt: "eof"},
		{name: "canceled while closing", cancelAt: "close"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			wav := playbackFixtureWAV(64, 2)
			size := int64(len(wav))
			atEOF, atClose, done := make(chan struct{}), make(chan struct{}), make(chan struct{})
			eofGate, closeGate := make(chan struct{}), make(chan struct{})
			allowEOF := sync.OnceFunc(func() { close(eofGate) })
			allowClose := sync.OnceFunc(func() { close(closeGate) })
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			store := &durationPlaybackStorage{
				fakePlaybackStorage: &fakePlaybackStorage{info: map[string]*storage.ObjectInfo{durationTestKey: {Size: size}}},
				open: func(proofCtx context.Context) (io.ReadCloser, int64, error) {
					b := bytes.NewReader(wav)
					return durationPlaybackBody{
						Reader: durationReadFunc(func(p []byte) (int, error) {
							if b.Len() > 0 {
								return b.Read(p)
							}
							close(atEOF)
							select {
							case <-proofCtx.Done():
								return 0, proofCtx.Err()
							case <-eofGate:
								return 0, io.EOF
							}
						}),
						close: func() error {
							close(atClose)
							<-closeGate
							return nil
						},
					}, size, nil
				},
			}
			h, router := durationTestRoute(store, wav)
			r := durationTestRequest(t, "?includeSourceDuration=1").WithContext(ctx)
			rec := &durationResponseRecorder{ResponseRecorder: httptest.NewRecorder()}
			go func() {
				defer close(done)
				router.ServeHTTP(rec, r)
			}()
			defer func() {
				cancel()
				allowEOF()
				allowClose()
				awaitDurationSignal(t, done, "route cleanup")
			}()
			assertHeld := func(phase string, entered <-chan struct{}) {
				t.Helper()
				awaitDurationSignal(t, entered, phase)
				if len(h.durationWorkers) != 1 {
					t.Fatalf("permit not held during %s", phase)
				}
				if rec.published.Load() {
					t.Fatalf("response published before %s finished", phase)
				}
			}
			assertHeld("EOF", atEOF)
			if tc.cancelAt == "eof" {
				cancel()
			} else {
				allowEOF()
			}
			assertHeld("Close", atClose)
			if tc.cancelAt == "close" {
				cancel()
				assertHeld("canceled Close", atClose)
			}
			allowClose()
			awaitDurationSignal(t, done, "response")
			var response PlaybackURLResponse
			if err := json.Unmarshal(rec.Body.Bytes(), &response); err != nil || rec.Code != http.StatusOK || len(response.URLs) != 1 ||
				response.URLs[0].URL == "" || response.URLs[0].SourceDurationMs != tc.ms || len(h.durationWorkers) != 0 {
				t.Fatalf("after cleanup: %d %s (decode = %v, permits = %d)", rec.Code, rec.Body.String(), err, len(h.durationWorkers))
			}
		})
	}
}

func TestPlaybackURLSourceDurationUsesInternalGET(t *testing.T) {
	wav := playbackFixtureWAV(64, 2)
	var heads, gets atomic.Int32
	internal := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/probe-audio/"+durationTestKey || r.Header.Get("Range") != "" || !strings.HasPrefix(r.Header.Get("Authorization"), "AWS4-HMAC-SHA256 ") {
			t.Errorf("unexpected internal request: %s %s", r.Method, r.URL.Path)
			http.Error(w, "unexpected request", http.StatusBadRequest)
			return
		}
		w.Header().Set("Last-Modified", time.Unix(0, 0).UTC().Format(http.TimeFormat))
		w.Header().Set("Content-Length", strconv.Itoa(len(wav)))
		switch r.Method {
		case http.MethodHead:
			heads.Add(1)
		case http.MethodGet:
			gets.Add(1)
			_, _ = w.Write(wav)
		default:
			t.Errorf("unexpected method: %s", r.Method)
		}
	}))
	defer internal.Close()
	const public = "media.fixture.invalid"
	_, router := durationTestRoute(playbackProbeStorage(t, internal.URL, "https://"+public), wav)
	for _, tc := range []struct {
		name, query string
		ms          int64
		gets        int32
	}{
		{name: "default is HEAD only"},
		{name: "opt in adds one internal GET", query: "?includeSourceDuration=1", ms: 2, gets: 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			beforeHead, beforeGET := heads.Load(), gets.Load()
			rec := httptest.NewRecorder()
			router.ServeHTTP(rec, durationTestRequest(t, tc.query))
			var response PlaybackURLResponse
			if err := json.Unmarshal(rec.Body.Bytes(), &response); err != nil || rec.Code != http.StatusOK || len(response.URLs) != 1 {
				t.Fatalf("status=%d decode=%v URLs=%d", rec.Code, err, len(response.URLs))
			}
			item := response.URLs[0]
			signed, err := url.Parse(item.URL)
			if err != nil || signed.Host != public || signed.Path != "/probe-audio/"+durationTestKey || item.SourceRevision == "" || item.SourceDurationMs != tc.ms {
				t.Fatalf("signed descriptor mismatch: duration=%d", item.SourceDurationMs)
			}
			if heads.Load()-beforeHead != 1 || gets.Load()-beforeGET != tc.gets {
				t.Fatalf("internal HEAD/GET counts = %d/%d", heads.Load()-beforeHead, gets.Load()-beforeGET)
			}
		})
	}
}
