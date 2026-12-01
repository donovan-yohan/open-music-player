package api

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/storage"
)

const exactPlaybackPath = "/api/v1/playback/urls"

type exactPlaybackProbeRepo struct {
	owner uuid.UUID
	*db.LibraryTrack
	exactReads, legacyReads int
}

func (f *exactPlaybackProbeRepo) ExactLibraryPlayback(_ context.Context, owner uuid.UUID, id int64) (*db.LibraryTrack, error) {
	f.exactReads++
	if f.LibraryTrack == nil || owner != f.owner || id != f.ID {
		return nil, db.ErrTrackNotInLibrary
	}
	row := *f.LibraryTrack
	return &row, nil
}

func (f *exactPlaybackProbeRepo) IsTrackInLibrary(_ context.Context, owner uuid.UUID, id int64) (bool, error) {
	f.legacyReads++
	return f.LibraryTrack != nil && owner == f.owner && id == f.ID, nil
}

type exactPlaybackProbeStorage struct {
	*durationPlaybackStorage
	hold func(string)
}

func (s *exactPlaybackProbeStorage) StatObject(ctx context.Context, key string) (*storage.ObjectInfo, error) {
	info, err := s.durationPlaybackStorage.StatObject(ctx, key)
	if s.hold != nil {
		s.hold("stat")
	}
	return info, err
}

func (s *exactPlaybackProbeStorage) PresignGetObject(ctx context.Context, key string, ttl time.Duration) (string, error) {
	signed, err := s.durationPlaybackStorage.PresignGetObject(ctx, key, ttl)
	if s.hold != nil {
		s.hold("presign")
	}
	return signed, err
}

func (s *exactPlaybackProbeStorage) OpenPlaybackSource(ctx context.Context, key string, size int64) (io.ReadCloser, int64, error) {
	body, n, err := s.durationPlaybackStorage.OpenPlaybackSource(ctx, key, size)
	if s.hold != nil && body != nil {
		closeBody := body.Close
		body = durationPlaybackBody{Reader: body, close: func() error {
			s.hold("duration-close")
			return closeBody()
		}}
	}
	return body, n, err
}

func exactPlaybackProbeFixture() (*Router, *exactPlaybackProbeRepo, *fakePlaybackTrackRepo, *exactPlaybackProbeStorage) {
	owner := uuid.New()
	const id = 303
	key := storage.NewDownloadSourceKey("wav")
	wav := playbackFixtureWAV(64000, 1) // 2000 ms; catalog below intentionally differs.
	size := int64(len(wav))
	row := &db.LibraryTrack{
		Track: db.Track{
			ID: id, StorageKey: sql.NullString{String: key, Valid: true},
			FileSizeBytes:      sql.NullInt64{Int64: size, Valid: true},
			DurationMs:         sql.NullInt32{Int32: 1540, Valid: true},
			StoredSourceSHA256: playbackFixtureDigest(wav),
		},
		AddedAt: time.Unix(1234, 0).UTC(), MembershipIncarnation: "11", SourceIncarnation: "12",
	}
	repo := &exactPlaybackProbeRepo{owner: owner, LibraryTrack: row}
	ordinary := &fakePlaybackTrackRepo{tracks: map[int64]*db.Track{id: &row.Track}}
	objects := &exactPlaybackProbeStorage{durationPlaybackStorage: &durationPlaybackStorage{
		fakePlaybackStorage: &fakePlaybackStorage{info: map[string]*storage.ObjectInfo{key: {Size: size, ContentType: "audio/wav"}}},
		body:                wav,
		readSize:            size,
	}}
	svc := auth.NewService(nil, nil, stemsRouteTestSecret)
	router := NewRouterWithConfig(&RouterConfig{
		AuthService: svc, AuthHandlers: auth.NewHandlers(svc),
		PlaybackHandlers: NewPlaybackHandlers(ordinary, repo, objects),
	})
	return router, repo, ordinary, objects
}

func TestPlaybackExactLibraryRevisionFieldPresence(t *testing.T) {
	for _, tc := range []struct{ name, field string }{
		{name: "omitted"},
		{name: "empty", field: `,"librarySourceRevision":""`},
		{name: "null", field: `,"librarySourceRevision":null`},
		{name: "numeric", field: `,"librarySourceRevision":123`},
		{name: "object", field: `,"librarySourceRevision":{}`},
		{name: "malformed", field: `,"librarySourceRevision":"short"`},
		{name: "invalid occurrence", field: `,"librarySourceRevision":"","librarySourceRevision":%q`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			router, repo, ordinary, objects := exactPlaybackProbeFixture()
			field := tc.field
			if strings.Contains(field, "%q") {
				field = fmt.Sprintf(field, repo.ExactPlaybackRevision(repo.owner))
			}
			req := stemRevisionRequest(t, http.MethodPost, exactPlaybackPath, fmt.Sprintf(`{"trackIds":[%d]%s}`, repo.ID, field), repo.owner)
			rec := httptest.NewRecorder()
			router.ServeHTTP(rec, req)
			if tc.field == "" {
				if rec.Code != http.StatusOK || repo.legacyReads != 1 || ordinary.calls != 1 || repo.exactReads != 0 || len(objects.statKeys) != 1 || len(objects.presignKeys) != 1 {
					t.Fatalf("omission did not take ordinary playback: status=%d legacy=%d/%d exact=%d stat=%d signs=%d", rec.Code, repo.legacyReads, ordinary.calls, repo.exactReads, len(objects.statKeys), len(objects.presignKeys))
				}
				return
			}
			if repo.legacyReads != 0 || ordinary.calls != 0 || repo.exactReads != 0 || len(objects.statKeys) != 0 || len(objects.presignKeys) != 0 {
				t.Errorf("malformed exact selection reached dependencies: legacy=%d/%d exact=%d stat=%d signs=%d", repo.legacyReads, ordinary.calls, repo.exactReads, len(objects.statKeys), len(objects.presignKeys))
			}
			requireStemRevisionRefusal(t, rec, http.StatusBadRequest, "INVALID_REQUEST")
		})
	}
}

func TestPlaybackExactLibraryDurationProof(t *testing.T) {
	for _, tc := range []struct {
		name      string
		exact     bool
		query     string
		badDigest bool
		ms        int64
		opens     int
	}{
		{name: "exact without opt-in", exact: true},
		{name: "exact with byte proof", exact: true, query: "?includeSourceDuration=1", ms: 2000, opens: 1},
		{name: "exact with same-size wrong bytes", exact: true, query: "?includeSourceDuration=1", badDigest: true, opens: 1},
		{name: "legacy without opt-in"},
		{name: "legacy with byte proof", query: "?includeSourceDuration=1", ms: 2000, opens: 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			router, repo, _, objects := exactPlaybackProbeFixture()
			if tc.badDigest {
				objects.body[len(objects.body)-2] ^= 1 // Valid PCM, same length, different SHA-256.
			}
			body := fmt.Sprintf(`{"trackIds":[%d]}`, repo.ID)
			if tc.exact {
				body = exactPlaybackProbeBody(repo)
			}
			rec := httptest.NewRecorder()
			router.ServeHTTP(rec, stemRevisionRequest(t, http.MethodPost, exactPlaybackPath+tc.query, body, repo.owner))
			var response struct{ URLs []map[string]json.RawMessage }
			if err := json.Unmarshal(rec.Body.Bytes(), &response); err != nil || rec.Code != http.StatusOK || len(response.URLs) != 1 {
				t.Fatalf("expected one playback descriptor: status=%d decode=%v", rec.Code, err)
			}
			got, exists := response.URLs[0]["sourceDurationMs"]
			if (tc.ms == 0 && exists) || (tc.ms > 0 && string(got) != fmt.Sprint(tc.ms)) {
				t.Errorf("sourceDurationMs=%s (present=%t); want %d (zero means omitted), catalog=%d", got, exists, tc.ms, repo.DurationMs.Int32)
			}
			if len(objects.readKeys) != tc.opens || objects.closed != tc.opens {
				t.Errorf("proof opens/closes=%d/%d; want %d each", len(objects.readKeys), objects.closed, tc.opens)
			}
		})
	}
}

func exactPlaybackProbeBody(repo *exactPlaybackProbeRepo) string {
	return fmt.Sprintf(`{"trackIds":[%d],"librarySourceRevision":%q}`, repo.ID, repo.ExactPlaybackRevision(repo.owner))
}

func TestPlaybackExactLibraryRevalidatesHeldStorage(t *testing.T) {
	for _, tc := range []struct {
		stage, change string
		status, signs int
		code          string
	}{
		{"stat", "removed", http.StatusNotFound, 0, "TRACK_NOT_FOUND"},
		{"stat", "source ABA", http.StatusConflict, 0, "LIBRARY_SOURCE_CHANGED"},
		{"stat", "canceled", 0, 0, ""},
		{"stat", "temporary error", http.StatusServiceUnavailable, 0, "SERVICE_UNAVAILABLE"},
		{"stat", "unchanged", http.StatusOK, 1, ""},
		{"presign", "removed", http.StatusNotFound, 1, "TRACK_NOT_FOUND"},
		{"presign", "membership ABA", http.StatusConflict, 1, "LIBRARY_SOURCE_CHANGED"},
		{"presign", "source ABA", http.StatusConflict, 1, "LIBRARY_SOURCE_CHANGED"},
		{"presign", "canceled", 0, 1, ""},
		{"presign", "unchanged", http.StatusOK, 1, ""},
		{"duration-close", "source ABA", http.StatusConflict, 1, "LIBRARY_SOURCE_CHANGED"},
		{"duration-close", "canceled", 0, 1, ""},
		{"duration-close", "unchanged", http.StatusOK, 1, ""},
	} {
		t.Run(tc.stage+"/"+tc.change, func(t *testing.T) {
			router, repo, ordinary, objects := exactPlaybackProbeFixture()
			if tc.change == "temporary error" {
				objects.statErr = errors.New("fixture storage temporarily unavailable")
			}
			path := exactPlaybackPath
			if tc.stage == "duration-close" {
				path += "?includeSourceDuration=1"
			}
			ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			req := stemRevisionRequest(t, http.MethodPost, path, exactPlaybackProbeBody(repo), repo.owner).WithContext(ctx)
			entered, release, done := make(chan struct{}), make(chan struct{}), make(chan struct{})
			unblock := sync.OnceFunc(func() { close(release) })
			objects.hold = func(stage string) {
				if stage == tc.stage {
					close(entered)
					<-release
				}
			}
			rec := httptest.NewRecorder()
			go func() {
				defer close(done)
				router.ServeHTTP(rec, req)
			}()
			t.Cleanup(func() {
				cancel()
				unblock()
				<-done
			})
			select {
			case <-entered:
			case <-done:
				t.Fatalf("request returned before held %s (status=%d)", tc.stage, rec.Code)
			case <-ctx.Done():
				t.Fatalf("request did not reach held %s", tc.stage)
			}
			// Mutate only while the handler is held, then publish before it resumes.
			switch tc.change {
			case "removed":
				repo.LibraryTrack = nil
			case "membership ABA":
				repo.MembershipIncarnation = "15" // Same owner, track and added_at.
			case "source ABA":
				repo.SourceIncarnation = "16" // Same key, digest, size and catalog duration.
			case "canceled":
				cancel()
			}
			unblock()
			<-done
			if len(objects.presignKeys) != tc.signs || len(objects.statKeys) != 1 {
				t.Errorf("stat/sign calls=%d/%d; want 1/%d", len(objects.statKeys), len(objects.presignKeys), tc.signs)
			}
			if ordinary.calls != 0 || repo.legacyReads != 0 {
				t.Error("exact path reached legacy repository")
			}
			if tc.change == "canceled" {
				if rec.Header().Get("Content-Type") != "" || rec.Body.Len() != 0 {
					t.Error("canceled exact request wrote a response")
				}
				return
			}
			if tc.status != http.StatusOK {
				requireStemRevisionRefusal(t, rec, tc.status, tc.code)
				return
			}
			var response PlaybackURLResponse
			if err := json.Unmarshal(rec.Body.Bytes(), &response); err != nil || rec.Code != http.StatusOK || len(response.URLs) != 1 || response.URLs[0].URL == "" {
				t.Fatalf("unchanged selection did not receive a URL: status=%d decode=%v", rec.Code, err)
			}
			if tc.stage == "duration-close" && (objects.closed != 1 || response.URLs[0].SourceDurationMs != 2000) {
				t.Fatal("unchanged selection did not receive settled WAV proof")
			}
		})
	}
}
