package api

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/golang-jwt/jwt/v5"
	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/download"
	"github.com/openmusicplayer/backend/internal/processor"
	"github.com/openmusicplayer/backend/internal/storage"
)

func TestPlayAlongIngestionVisibility(t *testing.T) {
	database := privateFenceTestDB(t)
	ctx, stop := context.WithTimeout(t.Context(), privateFenceSQLTimeout)
	defer stop()
	owner := seedMixUser(t, database, uuid.NewString()+"@example.test")
	t.Cleanup(func() {
		ctx, stop := context.WithTimeout(context.Background(), privateFenceSQLTimeout)
		defer stop()
		if _, err := database.ExecContext(ctx, `DELETE FROM users WHERE id=$1`, owner); err != nil {
			t.Error(err)
		}
	})
	dir := t.TempDir()
	fixture := filepath.Join(dir, "original.mp3")
	if output, err := exec.CommandContext(ctx, "ffmpeg", "-v", "error", "-f", "lavfi", "-i", "anullsrc=r=22050:cl=mono", "-t", "2.25", "-c:a", "libmp3lame", fixture).CombinedOutput(); err != nil {
		t.Fatalf("generate synthetic audio: %v %s", err, output)
	}
	probe, err := exec.LookPath("ffprobe")
	if err != nil {
		t.Fatal(err)
	}
	infoPath := filepath.Join(dir, "extractor.json")
	const extractor = `#!/bin/sh
set -eu
while [ "$1" != -o ]; do shift; done
case "$3" in https://www.youtube.com/watch\?v=*|https://soundcloud.com/fixtures/*) ;; *) exit 5;; esac
base="${2%.*}"
/bin/cp "$PLAY_ALONG_FIXTURE_AUDIO" "${base}.mp3"
/bin/cp "$PLAY_ALONG_FIXTURE_INFO" "${base}.info.json"
`
	if err := os.WriteFile(filepath.Join(dir, "yt-dlp"), []byte(extractor), 0700); err != nil {
		t.Fatal(err)
	}
	// The real downloader cannot be used. All provider output and audio is local.
	t.Setenv("PATH", strings.Join([]string{dir, filepath.Dir(probe), "/usr/bin", "/bin"}, string(os.PathListSeparator)))
	t.Setenv("PLAY_ALONG_FIXTURE_AUDIO", fixture)
	t.Setenv("PLAY_ALONG_FIXTURE_INFO", infoPath)
	objects := make(playAlongIngestObjects)
	fixtureAlbum := "Source Album " + uuid.NewString()
	var lastJob *download.DownloadJob
	proc := processor.New(&processor.ProcessorConfig{TrackRepo: db.NewTrackRepository(database), LibraryRepo: db.NewLibraryRepository(database), Storage: objects})
	repo := db.NewPlayAlongRepository(database, "fixture-ingest-v1")
	outbound := 0
	var normalizedEndMS int
	handlers := NewPlayAlongHandlers(t.Context(), PlayAlongConfig{Repository: repo, ResolveLyrics: func(_ context.Context, s db.PlayAlongSource) PlayAlongLyricResult {
		outbound++
		native, ok := s.NativeLyricSource()
		if !ok || native.Title != "Fixture public" || native.Artist != "Source Artist" || native.Album != fixtureAlbum ||
			native.DurationMS < 2240 || native.DurationMS > 2400 || s.Title != "Catalog rename" {
			t.Errorf("dispatch did not carry source-native identity and probed audio extent: source=%+v native=%+v", s, native)
		}
		// A last start-only LRC line is normalized through the source's end.
		normalizedEndMS = native.DurationMS
		return PlayAlongLyricResult{Status: "ready", Cues: json.RawMessage(fmt.Sprintf(`{"provider":"lrclib","provider_id":"7","match":"metadata","timing":"line","lines":[{"start_ms":1900,"end_ms":%d,"text":"fixture cue"}]}`, normalizedEndMS))}
	}})
	t.Cleanup(handlers.Close)
	secret := uuid.NewString()
	router := NewRouterWithConfig(&RouterConfig{AuthService: auth.NewService(nil, nil, secret), PlayAlongHandlers: handlers})
	bearer, err := jwt.NewWithClaims(jwt.SigningMethodHS256, auth.Claims{UserID: owner.String(), RegisteredClaims: jwt.RegisteredClaims{
		ExpiresAt: jwt.NewNumericDate(time.Now().Add(time.Minute)),
	}}).SignedString([]byte(secret))
	if err != nil {
		t.Fatal(err)
	}
	get := func(t *testing.T, id int64, rev string, before, delta int, want string) playAlongResponse {
		t.Helper()
		req := httptest.NewRequest(http.MethodGet, fmt.Sprintf("/api/v1/tracks/%d/play-along?lyrics=resolve&source_revision=%s", id, rev), nil)
		req.Header.Set("Authorization", "Bearer "+bearer)
		w := httptest.NewRecorder()
		router.ServeHTTP(w, req)
		var payload playAlongResponse
		if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &payload) != nil || payload.Lyrics.Status != want || outbound-before != delta ||
			(len(payload.Lyrics.Cues) != 0) != (want == "ready") {
			t.Fatalf("lyrics: HTTP %d, outbound delta %d, result %s; expected delta %d status %s", w.Code, outbound-before, w.Body, delta, want)
		}
		return payload
	}
	newJob := func(t *testing.T, name, provider, availability string, change func(map[string]any)) *download.DownloadJob {
		t.Helper()
		videoID := "fixture1234"
		if name == "public" {
			// A new title on the same upload and bytes cannot supersede
			// the unlisted predecessor's lack of public lyric evidence.
			videoID = "fixture5678"
		}
		youTube := "https://www.youtube.com/watch?v=" + videoID
		url := youTube
		entry := map[string]any{"id": videoID, "extractor_key": "Youtube", "webpage_url": youTube, "availability": availability, "live_status": "not_live",
			"title": "Fixture " + name, "artist": "Source Artist", "uploader": "Channel Not Artist", "duration": 2, "album": fixtureAlbum,
			"_version": map[string]any{"version": "2026.10.26"}}
		if provider == "soundcloud" {
			url = "https://soundcloud.com/fixtures/visible"
			entry["extractor_key"], entry["webpage_url"] = "Soundcloud", url
		}
		if change != nil {
			change(entry)
		}
		b, err := json.Marshal(entry)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(infoPath, b, 0600); err != nil {
			t.Fatal(err)
		}
		return &download.DownloadJob{ID: uuid.NewString(), UserID: owner.String(), SourceType: provider, URL: url, Artist: "Job Artist Is Not Evidence"}
	}
	registered := make(map[int64]bool)
	process := func(t *testing.T, ctx context.Context, job *download.DownloadJob, progress func(int)) error {
		t.Helper()
		err := proc.Process(ctx, job, progress)
		// Process can commit a track even when adding it to the Library fails.
		if job.TrackID != nil && !registered[*job.TrackID] {
			id := *job.TrackID
			registered[id] = true
			t.Cleanup(func() {
				ctx, stop := context.WithTimeout(context.Background(), privateFenceSQLTimeout)
				defer stop()
				var key string
				if err := database.QueryRowContext(ctx, `SELECT storage_key FROM tracks WHERE id=$1`, id).Scan(&key); err != nil {
					t.Error(err)
					return
				}
				if _, owned := objects[key]; !owned {
					t.Error("refusing cleanup for a track outside this fixture's in-memory object store")
					return
				}
				if _, err := database.ExecContext(ctx, `DELETE FROM tracks WHERE id=$1 AND storage_key=$2`, id, key); err != nil {
					t.Error(err)
				}
			})
		}
		return err
	}
	seed := func(t *testing.T, name, provider, availability string, change func(map[string]any)) (int64, db.PlayAlongSource) {
		t.Helper()
		job := newJob(t, name, provider, availability, change)
		if err := process(t, ctx, job, func(int) {}); err != nil || job.TrackID == nil {
			t.Fatalf("durable fixture ingestion: track assigned=%v err=%v", job.TrackID != nil, err)
		}
		lastJob = job
		id := *job.TrackID
		src, _, err := repo.Get(ctx, owner, id)
		if err != nil || src.Revision() == "" || src.SHA256 != fmt.Sprintf("sha256:%x", sha256.Sum256(objects[src.StorageKey])) {
			t.Fatalf("ingestion did not commit the known object: err=%v", err)
		}
		return id, src
	}
	t.Run("library-failure-cleanup", func(t *testing.T) {
		var committed int64
		t.Run("failure-after-track-commit", func(t *testing.T) {
			job := newJob(t, "partial-commit", "youtube", "public", nil)
			jobCtx, cancel := context.WithCancel(ctx)
			defer cancel()
			err := process(t, jobCtx, job, func(progress int) {
				if progress == 80 { // the track committed, but Library insertion has not run
					cancel()
				}
			})
			if !errors.Is(err, context.Canceled) || !strings.Contains(err.Error(), "library insertion failed") || job.TrackID == nil {
				t.Fatalf("expected Library failure after a track commit: track assigned=%v err=%v", job.TrackID != nil, err)
			}
			committed = *job.TrackID
			var track, membership bool
			if err := database.QueryRowContext(ctx, `SELECT EXISTS(SELECT FROM tracks WHERE id=$1),
				EXISTS(SELECT FROM user_library WHERE user_id=$2 AND track_id=$1)`, committed, owner).Scan(&track, &membership); err != nil || !track || membership {
				t.Fatalf("partial commit witness: track=%v membership=%v err=%v", track, membership, err)
			}
		})
		if committed != 0 {
			var remains bool
			if err := database.QueryRowContext(ctx, `SELECT EXISTS(SELECT FROM tracks WHERE id=$1)`, committed).Scan(&remains); err != nil || remains {
				t.Errorf("partial-commit track survived its fixture cleanup: remains=%v err=%v", remains, err)
			}
		}
	})
	for _, test := range []struct {
		name, provider, availability string
		change                       func(map[string]any)
	}{
		{"unlisted", "youtube", "unlisted", nil},
		{"private", "youtube", "private", nil},
		{"unknown", "youtube", "unknown", func(r map[string]any) { delete(r, "availability") }},
		{"unqualified-extractor", "youtube", "public", func(r map[string]any) { delete(r, "_version") }},
		{"mismatched-source", "youtube", "public", func(r map[string]any) { r["id"] = "different12" }},
		{"missing-native-credit", "youtube", "public", func(r map[string]any) { delete(r, "artist") }},
		{"wrong-playable-duration", "youtube", "public", func(r map[string]any) { r["duration"] = 70 }},
		{"soundcloud", "soundcloud", "public", nil},
	} {
		t.Run(test.name, func(t *testing.T) {
			id, s := seed(t, test.name, test.provider, test.availability, test.change)
			get(t, id, s.Revision(), outbound, 0, "unavailable")
			var noReceipt bool
			if err := database.QueryRowContext(ctx, `SELECT play_along_lyric_source IS NULL FROM tracks WHERE id=$1`, id).Scan(&noReceipt); err != nil || !noReceipt {
				t.Fatalf("ineligible durable row retained an affirmative receipt: %v", err)
			}
		})
	}
	legacyID, legacyRevision := seed(t, "dedup-legacy", "youtube", "unlisted", nil)
	get(t, legacyID, legacyRevision.Revision(), outbound, 0, "unavailable")
	id, deduped := seed(t, "dedup-legacy", "youtube", "public", nil)
	if id != legacyID || legacyRevision.Revision() != deduped.Revision() {
		t.Fatal("duplicate download replaced its predecessor's object")
	}
	get(t, id, deduped.Revision(), outbound, 0, "unavailable")
	id, public := seed(t, "public", "youtube", "public", nil)
	if id == legacyID {
		t.Fatal("distinct public upload collapsed into the unlisted predecessor")
	}
	// Simulate the worker replaying the same persisted job after a successful
	// processor run but failed lifecycle completion. The provider rendition can
	// change without changing its metadata or object size.
	claim, err := repo.Claim(ctx, owner, public)
	if err != nil || claim == uuid.Nil {
		t.Fatalf("claim initial chart: %v", err)
	}
	if err := repo.Finish(ctx, owner, public, claim, json.RawMessage(fixtureChart)); err != nil {
		t.Fatal(err)
	}
	firstBytes := bytes.Clone(objects[public.StorageKey])
	replacement := filepath.Join(dir, "redownload.mp3")
	if output, err := exec.CommandContext(ctx, "ffmpeg", "-v", "error", "-f", "lavfi", "-i", "sine=frequency=660:sample_rate=22050", "-t", "2.25", "-c:a", "libmp3lame", replacement).CombinedOutput(); err != nil {
		t.Fatalf("generate retry audio: %v %s", err, output)
	}
	retryBytes, err := os.ReadFile(replacement)
	if err != nil || len(firstBytes) != len(retryBytes) || bytes.Equal(firstBytes, retryBytes) {
		t.Fatalf("retry must use different same-sized audio: %d vs %d bytes (%v)", len(firstBytes), len(retryBytes), err)
	}
	t.Setenv("PLAY_ALONG_FIXTURE_AUDIO", replacement)
	retry := *lastJob
	retry.Status, retry.Progress, retry.TrackID = download.StatusQueued, 0, nil
	retry.RetryCount++
	proc = processor.New(&processor.ProcessorConfig{TrackRepo: db.NewTrackRepository(database), LibraryRepo: db.NewLibraryRepository(database), Storage: objects})
	beforeRetry := len(objects)
	if err := process(t, ctx, &retry, func(int) {}); err != nil || retry.TrackID == nil || *retry.TrackID != id {
		t.Fatalf("same-job retry did not settle to canonical track %d: %v", id, err)
	}
	current, chord, err := repo.Get(ctx, owner, id)
	if err != nil || current.Revision() != public.Revision() || chord.State != db.PlayAlongChordReady {
		t.Fatalf("same-job retry changed the committed source/ready chart: revision=%q chart=%q err=%v", current.Revision(), chord.State, err)
	}
	if !bytes.Equal(firstBytes, objects[current.StorageKey]) {
		t.Fatal("same-job retry overwrote the canonical bytes while the original revision and chart stayed ready")
	}
	if len(objects) != beforeRetry {
		t.Fatal("deduplicated retry did not discard its unreferenced attempt object")
	}
	if _, err := database.ExecContext(ctx, `UPDATE tracks SET title='Catalog rename',artist='Other credit',album='Other release',duration_ms=47000 WHERE id=$1`, id); err != nil {
		t.Fatal(err)
	}
	ready := get(t, id, public.Revision(), outbound, 1, "ready")
	if ready.DurationMS != normalizedEndMS {
		t.Fatalf("wire duration %d does not match normalized final lyric cue end %d", ready.DurationMS, normalizedEndMS)
	}
	if _, err := database.ExecContext(ctx, `UPDATE tracks SET source_url=source_url || '&replaced=1' WHERE id=$1`, id); err != nil {
		t.Fatal(err)
	}
	retired := get(t, id, public.Revision(), outbound, 0, "unavailable")
	if ready.LyricRevision == retired.LyricRevision || ready.SourceRevision != retired.SourceRevision {
		t.Fatal("source URL replacement must retire lyrics independently of byte identity")
	}
	if retired.DurationMS != ready.DurationMS {
		t.Fatal("lyric eligibility change altered the duration of identical source bytes")
	}
	retry.TrackID = nil
	if err := process(t, ctx, &retry, func(int) {}); !errors.Is(err, db.ErrImportReplayMismatch) || retry.TrackID != nil || len(objects) != beforeRetry {
		t.Fatal("stale replay accepted a replaced source or leaked its attempt")
	}
}

type playAlongIngestObjects map[string][]byte

func (s playAlongIngestObjects) PutDownloadObject(_ context.Context, key string, r io.Reader, size int64, _ string) error {
	b, err := io.ReadAll(r)
	if err != nil || size != int64(len(b)) {
		return fmt.Errorf("fixture upload mismatch: %v", err)
	}
	s[key] = b
	return nil
}

func (s playAlongIngestObjects) DeleteDownloadObject(_ context.Context, key string) error {
	delete(s, key)
	return nil
}

func (s playAlongIngestObjects) GetObject(context.Context, string) (io.ReadCloser, *storage.ObjectInfo, error) {
	return nil, nil, fmt.Errorf("unexpected fixture object re-read")
}
