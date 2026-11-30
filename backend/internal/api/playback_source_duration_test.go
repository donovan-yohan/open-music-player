package api

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/storage"
)

type durationPlaybackStorage struct {
	*fakePlaybackStorage
	open     func(context.Context) (io.ReadCloser, int64, error)
	body     []byte
	readErr  error
	closeErr error
	readSize int64
	readKeys []string
	closed   int
	deadline bool
}

type durationPlaybackBody struct {
	io.Reader
	close func() error
}

func (b durationPlaybackBody) Close() error { return b.close() }

func (s *durationPlaybackStorage) OpenPlaybackSource(ctx context.Context, key string, _ int64) (io.ReadCloser, int64, error) {
	s.readKeys = append(s.readKeys, key)
	if s.open != nil {
		return s.open(ctx)
	}
	if s.deadline {
		<-ctx.Done()
		return nil, 0, ctx.Err()
	}
	if s.readErr != nil {
		return nil, 0, s.readErr
	}
	return durationPlaybackBody{bytes.NewReader(s.body), func() error { s.closed++; return s.closeErr }},
		s.readSize, nil
}

func durationPlaybackFixtureURL(contentType string) string {
	ext := ".wav"
	if contentType == "audio/mpeg" {
		ext = ".mp3"
	}
	return "https://fixture.invalid/audio" + ext + "?signature=fixture"
}

func (s *durationPlaybackStorage) PresignGetObject(ctx context.Context, key string, ttl time.Duration) (string, error) {
	_, err := s.fakePlaybackStorage.PresignGetObject(ctx, key, ttl)
	return durationPlaybackFixtureURL(s.info[key].ContentType), err
}

func playbackFixtureDigest(b []byte) string { return fmt.Sprintf("sha256:%x", sha256.Sum256(b)) }

// Generate little-endian PCM16 at 32 kHz with whole source frames.
func playbackFixtureWAV(frames int, channels uint16) []byte {
	const sampleRate = 32000
	block := channels * 2
	wav := make([]byte, 44+frames*int(block))
	copy(wav, "RIFF\x00\x00\x00\x00WAVEfmt ")
	binary.LittleEndian.PutUint32(wav[4:], uint32(len(wav)-8))
	binary.LittleEndian.PutUint32(wav[16:], 16)
	binary.LittleEndian.PutUint16(wav[20:], 1)
	binary.LittleEndian.PutUint16(wav[22:], channels)
	binary.LittleEndian.PutUint32(wav[24:], sampleRate)
	binary.LittleEndian.PutUint32(wav[28:], sampleRate*uint32(block))
	binary.LittleEndian.PutUint16(wav[32:], block)
	binary.LittleEndian.PutUint16(wav[34:], 16)
	copy(wav[36:], "data")
	binary.LittleEndian.PutUint32(wav[40:], uint32(len(wav)-44))
	return wav
}

func TestPlaybackURLSourceDuration(t *testing.T) {
	wav := playbackFixtureWAV(64000, 1)
	// A different valid PCM sample, with all headers, metadata and length intact.
	changed := bytes.Clone(wav)
	changed[len(changed)-2] ^= 1
	// Floor (not nearest) for 63,999 frames at 32 kHz.
	fraction := playbackFixtureWAV(63999, 2)

	badWav := bytes.Clone(wav)
	binary.LittleEndian.PutUint32(badWav[40:], uint32(len(badWav)-45)) // partial PCM frame
	owner := uuid.MustParse("11111111-1111-1111-1111-111111111111")
	fixtureKey := durationTestKey
	private := db.PrivateImportIntent{OwnerID: owner, AttemptID: uuid.MustParse("2259683e-10ce-4047-bf3f-21957b4508e4")}
	tests := []struct {
		name              string
		body, canonical   []byte
		key               string
		contentType       string
		catalog, duration int
		read              bool
		missingDigest     bool
		noRevision        bool
		readErr           error
		closeErr          error
		readSizeDelta     int64
		batch, nonmember  bool
		duplicateIDs      bool
		query             string
		noQuery           bool
		busy, deadline    bool
		tooLarge, private bool
	}{
		{name: "authoritative", body: wav, canonical: wav, catalog: 1800, duration: 2000, read: true},
		{name: "ordinary singleton", body: wav, canonical: wav, noQuery: true},
		{name: "zero is not opt in", body: wav, canonical: wav, query: "?includeSourceDuration=0"},
		{name: "true is not opt in", body: wav, canonical: wav, query: "?includeSourceDuration=true"},
		{name: "duplicate query is not opt in", body: wav, canonical: wav, query: "?includeSourceDuration=1&includeSourceDuration=1"},
		{name: "malformed query is not opt in", body: wav, canonical: wav, query: "?includeSourceDuration=1&includeSourceDuration=%xx"},
		{name: "distinct singleton with duplicate IDs", body: wav, canonical: wav, duration: 2000, read: true, duplicateIDs: true},
		{name: "changed catalog", body: wav, canonical: wav, catalog: 9999, duration: 2000, read: true},
		{name: "new revision", body: changed, canonical: changed, key: "download-source/v1/847ea8ad-1601-4df9-b31e-3787044a7bcb.wav", catalog: 2000, duration: 2000, read: true},
		{name: "whole milliseconds floor", body: fraction, canonical: fraction, catalog: 2000, duration: 1999, read: true},
		{name: "same size wrong bytes and unchanged etag", body: changed, canonical: wav, read: true},
		{name: "short object", body: wav[:len(wav)-1], canonical: wav, read: true},
		{name: "valid prefix with extra byte", body: append(bytes.Clone(wav), 0), canonical: wav, read: true},
		{name: "GET length disagrees", body: wav, canonical: wav, read: true, readSizeDelta: 1},
		{name: "GET length unavailable", body: wav, canonical: wav, read: true, readSizeDelta: -int64(len(wav)) - 1},
		{name: "body close fails", body: wav, canonical: wav, read: true, closeErr: errors.New("close failed")},
		{name: "hash match is not codec proof", body: badWav, canonical: badWav, read: true},
		{name: "non WAV omitted", body: wav, canonical: wav, key: strings.TrimSuffix(fixtureKey, ".wav") + ".mp3", contentType: "audio/mpeg", catalog: 750},
		{name: "private import omitted", body: wav, canonical: wav, key: private.ObjectKey(), contentType: "audio/mpeg", private: true},
		{name: "missing revision", body: wav, canonical: wav, missingDigest: true, noRevision: true},
		{name: "writable legacy key", body: wav, canonical: wav, key: "legacy/private.wav", noRevision: true},
		{name: "object read unavailable", body: wav, canonical: wav, read: true, readErr: errors.New("private storage details")},
		{name: "worker capacity used", body: wav, canonical: wav, busy: true},
		{name: "proof deadline", body: wav, canonical: wav, read: true, deadline: true},
		{name: "byte budget", body: wav, canonical: wav, tooLarge: true},
		{name: "opted in batch", body: wav, canonical: wav, batch: true},
		{name: "nonmember", body: wav, canonical: wav, nonmember: true},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			key := tc.key
			if key == "" {
				key = fixtureKey
			}
			size := int64(len(tc.canonical))
			if tc.tooLarge {
				size = playbackDurationMaxBytes + 1
			}
			contentType := tc.contentType
			if contentType == "" {
				contentType = "audio/wav"
			}
			digest := playbackFixtureDigest(tc.canonical)
			if tc.missingDigest {
				digest = ""
			}
			store := &durationPlaybackStorage{
				fakePlaybackStorage: &fakePlaybackStorage{info: map[string]*storage.ObjectInfo{key: {Size: size, ETag: "unchanged-etag", ContentType: contentType}}},
				body:                tc.body, readSize: size + tc.readSizeDelta, readErr: tc.readErr, closeErr: tc.closeErr, deadline: tc.deadline,
			}
			track := &db.Track{ID: 42, StorageKey: sql.NullString{String: key, Valid: true},
				FileSizeBytes: sql.NullInt64{Int64: size, Valid: true}, StoredSourceSHA256: digest,
				DurationMs:         sql.NullInt32{Int32: int32(tc.catalog), Valid: true},
				MetadataProvenance: json.RawMessage(`{"raw_provider":{"duration_ms":6000}}`), Private: tc.private}
			tracks := &fakePlaybackTrackRepo{tracks: map[int64]*db.Track{42: track, 43: {ID: 43}}}
			library := &fakePlaybackLibraryRepo{allowed: map[int64]bool{42: !tc.nonmember, 43: true}}
			handler := NewPlaybackHandlers(tracks, library, store)
			if tc.busy {
				for range playbackDurationWorkers {
					handler.durationWorkers <- struct{}{}
				}
			}
			handler.now = func() time.Time { return time.Date(2026, 11, 30, 12, 0, 0, 0, time.UTC) }
			router := NewRouterWithConfig(&RouterConfig{AuthHandlers: auth.NewHandlers(nil),
				AuthService: auth.NewService(nil, nil, stemsRouteTestSecret), PlaybackHandlers: handler})
			request := `{"trackIds":[42]}`
			if tc.batch {
				request = `{"trackIds":[42,43]}`
			}
			if tc.duplicateIDs {
				request = `{"trackIds":[42,42]}`
			}
			query := tc.query
			if query == "" && !tc.noQuery {
				query = "?includeSourceDuration=1"
			}
			rec := httptest.NewRecorder()
			router.ServeHTTP(rec, stemRevisionRequest(t, http.MethodPost, "/api/v1/playback/urls"+query, request, owner))
			if tc.nonmember {
				if rec.Code != http.StatusNotFound || tracks.calls != 0 || len(store.statKeys)+len(store.readKeys)+len(store.presignKeys) != 0 {
					t.Fatalf("membership gate = %d, track reads = %d, object calls = %v / %v / %v", rec.Code, tracks.calls, store.statKeys, store.readKeys, store.presignKeys)
				}
				return
			}
			var wire struct {
				URLs []map[string]json.RawMessage `json:"urls"`
			}
			if err := json.Unmarshal(rec.Body.Bytes(), &wire); err != nil || rec.Code != 200 || len(wire.URLs) != 1 || rec.Header().Get("Cache-Control") != "no-store" {
				t.Fatalf("response: %d %s (%v)", rec.Code, rec.Body.String(), err)
			}
			item := wire.URLs[0]
			if string(item["url"]) != `"`+durationPlaybackFixtureURL(contentType)+`"` || len(store.statKeys) != 1 || store.statKeys[0] != key || len(store.presignKeys) != 1 || store.presignKeys[0] != key || strings.Contains(rec.Body.String(), key) || (digest != "" && strings.Contains(rec.Body.String(), digest)) {
				t.Fatalf("ordinary URL or custody changed: %s", rec.Body.String())
			}
			if tc.noRevision {
				if _, ok := item["sourceRevision"]; ok {
					t.Fatal("unexpected sourceRevision")
				}
			} else {
				privateOwner := uuid.Nil
				if tc.private {
					privateOwner = owner
				}
				want := db.StoredPlaybackRevision(42, key, digest, size, privateOwner)
				if want == "" || string(item["sourceRevision"]) != fmt.Sprintf("%q", want) {
					t.Fatalf("sourceRevision = %s; want %s", item["sourceRevision"], want)
				}
			}
			if tc.duration == 0 {
				if _, ok := item["sourceDurationMs"]; ok {
					t.Fatalf("unexpected duration: %s", rec.Body.String())
				}
			} else if got := string(item["sourceDurationMs"]); got != fmt.Sprint(tc.duration) {
				t.Fatalf("sourceDurationMs = %q; want %d (%s)", got, tc.duration, rec.Body.String())
			}
			wantReads, wantClosed := 0, 0
			if tc.read {
				wantReads = 1
				if tc.readErr == nil && !tc.deadline {
					wantClosed = 1
				}
			}
			if len(store.readKeys) != wantReads || (tc.read && store.readKeys[0] != key) || store.closed != wantClosed {
				t.Fatalf("proof body calls: %v, closed=%d", store.readKeys, store.closed)
			}
			if !tc.busy && len(handler.durationWorkers) != 0 {
				t.Fatal("optional proof did not release capacity")
			}
			if tc.name == "authoritative" || tc.name == "whole milliseconds floor" || tc.name == "ordinary singleton" || tc.name == "GET length disagrees" {
				t.Logf("PUBLIC_TEST_WIRE %s", bytes.TrimSpace(rec.Body.Bytes()))
			}
		})
	}
}
