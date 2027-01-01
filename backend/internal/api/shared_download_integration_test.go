package api

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/analyzer"
	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/download"
	"github.com/openmusicplayer/backend/internal/processor"
	"github.com/openmusicplayer/backend/internal/storage"
)

const sharedSource = "https://www.youtube.com/watch?v=ABCDEFGHIJK"

type sharedStore struct{ *householdStore }

func (s sharedStore) PutDownloadObject(_ context.Context, key string, r io.Reader, size int64, contentType string) error {
	data, err := io.ReadAll(r)
	if err != nil || int64(len(data)) != size || contentType != "audio/mpeg" || !storage.IsDownloadSourceKey(key) {
		return fmt.Errorf("invalid download")
	}
	s.Lock()
	defer s.Unlock()
	if s.data[key] != nil {
		return fmt.Errorf("attempted overwrite")
	}
	s.data[key] = data
	s.puts++
	return nil
}

func (s sharedStore) DeleteDownloadObject(ctx context.Context, k string) error {
	return s.DeleteObject(ctx, k)
}

func generateSharedAudio(t *testing.T, dir, noise string) []byte {
	t.Helper()
	return generateAudioChannels(t, dir, noise, "2")
}

func generateAudioChannels(t *testing.T, dir, noise, channels string) []byte {
	t.Helper()
	file := filepath.Join(dir, "source.mp3")
	if out, err := exec.CommandContext(t.Context(), "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "anoisesrc=r=48000:"+noise, "-ac", channels, "-c:a", "libmp3lame", "-q:a", "0", file).CombinedOutput(); err != nil {
		t.Fatalf("generate: %v %s", err, out)
	}
	audio, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	return audio
}

// Supply generated noise instead of a network source. No yt-dlp invocation can
// escape this directory. Keep the real processor, ffprobe and PostgreSQL.
func sharedDownloads(t *testing.T) (*catalogFixture, sharedStore, string, []byte) {
	t.Helper()
	f := newCatalogFixture(t, CatalogOptions{})
	if _, err := f.db.ConnectRadio(t.Context(), "youtube", "generated noise", time.Now().Add(time.Hour)); err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	audio := generateSharedAudio(t, dir, "d=36:seed=7")
	const info = `{"id":"ABCDEFGHIJK","extractor_key":"Youtube","title":"Fixture","artist":"Fixture Artist","duration":36,"availability":"public","license":"cc-zero","live_status":"not_live","webpage_url":"https://www.youtube.com/watch?v=ABCDEFGHIJK","format_id":"high","acodec":"aac","vcodec":"none","ext":"m4a","url":"https://r1.googlevideo.com/fixture","protocol":"https"}`
	const shim = `#!/bin/sh
set -eu
root=${0%/*}
prev=''; quality=''; format=''; out=''; probe=''
for arg do
  case "$prev" in
    -o) out="$arg";;
    --audio-quality) quality="$arg";;
    --format) format="$arg";;
  esac
  case "$arg" in
    --simulate) probe=1;;
    --download-sections) exit 12;;
  esac
  prev="$arg"
done
if [ -n "$probe" ]; then printf p >> "$root/probes"; cat "$root/info"; exit 0; fi
[ "$quality" = 0 ] && [ "$format" = 'bestaudio/best' ] && [ -n "$out" ] || exit 11
printf x >> "$root/pulls"
while [ -f "$root/hold" ]; do sleep 0.03; done
cp "$root/source.mp3" "${out%.*}.mp3"
printf '%s' '{"id":"ABCDEFGHIJK","extractor_key":"Youtube","title":"Fixture","artist":"Fixture Artist","duration":36,"availability":"public","live_status":"not_live","_version":{"version":"2026.10.26"}}' > "${out%.*}.info.json"
`
	for name, body := range map[string]string{"yt-dlp": shim, "info": info} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0700); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
	store := sharedStore{&householdStore{data: map[string][]byte{}}}
	f.router.catalog.Objects = store
	return f, store, dir, audio
}

func downloadProcessor(f *catalogFixture, store sharedStore) *processor.Processor {
	return processor.New(&processor.ProcessorConfig{TrackRepo: db.NewTrackRepository(f.db), LibraryRepo: db.NewLibraryRepository(f.db), Storage: store})
}

func manualDownload(ctx context.Context, p *processor.Processor, user uuid.UUID, source string) (int64, error) {
	job := &download.DownloadJob{ID: uuid.NewString(), UserID: user.String(), URL: source, SourceType: "youtube", Title: "Fixture", Artist: "Fixture Artist", DurationMs: 36000}
	if err := p.Process(ctx, job, func(int) {}); err != nil {
		return 0, err
	}
	return *job.TrackID, nil
}

func checkSharedObject(t *testing.T, store sharedStore, dir string, audio []byte) string {
	t.Helper()
	pulls, err := os.ReadFile(filepath.Join(dir, "pulls"))
	store.Lock()
	defer store.Unlock()
	if err != nil || string(pulls) != "x" || store.puts != 1 || store.deletes != 0 || len(store.data) != 1 {
		t.Fatalf("wanted one full download: pulls=%d puts=%d deletes=%d objects=%d err=%v", len(pulls), store.puts, store.deletes, len(store.data), err)
	}
	for key, data := range store.data {
		if !storage.IsDownloadSourceKey(key) || !bytes.Equal(data, audio) {
			t.Fatal("selected bytes not preserved")
		}
		return key
	}
	t.Fatal("missing object")
	return ""
}

func TestSharedDiscoverDownloadAcrossListeners(t *testing.T) {
	f, store, dir, audio := sharedDownloads(t)
	for i, u := range []uuid.UUID{f.account, f.other} {
		source := []string{sharedSource, "https://music.youtube.com/watch?v=ABCDEFGHIJK"}[i]
		p := downloadProcessor(f, store)
		id, err := manualDownload(t.Context(), p, u, source)
		if err != nil {
			t.Fatal(err)
		}
		f.count("user_library WHERE user_id=$1 AND track_id=$2", 1, u, id)
		f.count("user_library", i+1)
	}
	key := checkSharedObject(t, store, dir, audio)
	f.count("tracks WHERE storage_key=$1 AND source_file_hash=$2", 1, key, fmt.Sprintf("sha256:%x", sha256.Sum256(audio)))
	f.count("catalog_grants", 0)
	f.count("radio_media", 0)
	f.count("tracks WHERE play_along_lyric_source IS NOT NULL", 1)
}

func changeSharedFixture(t *testing.T, dir, name, old, replacement string) {
	t.Helper()
	path := filepath.Join(dir, name)
	raw, err := os.ReadFile(path)
	if err != nil || !bytes.Contains(raw, []byte(old)) {
		t.Fatalf("missing %s fixture input: %v", name, err)
	}
	if err := os.WriteFile(path, bytes.ReplaceAll(raw, []byte(old), []byte(replacement)), 0700); err != nil {
		t.Fatal(err)
	}
}

func TestSharedDownloadErrorContext(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	repo := db.NewTrackRepository(f.db)
	check := func(operation string, err error) {
		t.Helper()
		if !errors.Is(err, context.Canceled) || !strings.HasPrefix(err.Error(), operation+": ") {
			t.Errorf("%s: missing context or cause: %v", operation, err)
		}
	}
	_, err := f.db.RadioStatus(ctx)
	check("read radio status", err)
	_, err = repo.SharedDownloadsEnabled(ctx, "youtube")
	check("check active radio origin", err)
	_, _, err = repo.ClaimDownload(ctx, uuid.New())
	check("reserve download key", err)
	check("begin download put", repo.BeginDownloadPut(ctx, catalog.Download{}))
	check("complete download receipt", repo.CompleteDownload(ctx, catalog.Download{}))
	check("release unused download key", repo.AbandonDownload(ctx, "", false, false))
	check("quarantine attempted download", repo.AbandonDownload(ctx, "", true, false))
}

func TestSharedRadioFirstLyricEvidence(t *testing.T) {
	for _, tc := range []struct {
		name, file, from, to string
	}{
		{"public", "", "", ""},
		{"unpinned-transfer", "yt-dlp", "2026.10.26", "2026.01.01"},
		{"unlisted-transfer", "yt-dlp", "public", "unlisted"},
		{"wrong-extractor", "yt-dlp", "Youtube", "Soundcloud"},
		{"different-sidecar", "yt-dlp", "Fixture Artist", "Other Artist"},
		{"different-transfer-format", "yt-dlp", `"_version":`, `"format_id":"low","_version":`},
		{"null-transfer-page", "yt-dlp", `"_version":`, `"webpage_url":null,"_version":`},
		{"changed-artist", "info", "Fixture Artist", "Other Artist"},
		{"changed-format", "info", "high", "low"},
		{"live-now", "info", "not_live", "is_live"},
		{"legacy", "", "", ""},
		{"altered-duration", "", "", ""},
		{"corrupt-object", "", "", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f, store, dir, audio := sharedDownloads(t)
			if tc.file == "yt-dlp" {
				changeSharedFixture(t, dir, tc.file, tc.from, tc.to)
			}
			ctx := t.Context()
			d, err := downloadProcessor(f, store).AcquireRadio(ctx, sharedSource, 36000)
			if err != nil {
				t.Fatal(err)
			}
			f.count("tracks", 0)
			switch tc.name {
			case "legacy":
				// Recreate the deployed table shape with a completed file.
				f.mustExec(`ALTER TABLE song_downloads DROP COLUMN lyric_proof_hash, DROP COLUMN lyric_stream_ms`)
				if err := f.db.Migrate(); err != nil {
					t.Fatal(err)
				}
				f.count("song_downloads WHERE lyric_proof_hash IS NULL AND lyric_stream_ms IS NULL", 1)
			case "altered-duration":
				f.mustExec(`UPDATE song_downloads SET lyric_stream_ms=lyric_stream_ms+1`)
			case "corrupt-object":
				store.data[d.Key][100] ^= 1
				if _, err := manualDownload(ctx, downloadProcessor(f, store), f.other, sharedSource); !errors.Is(err, catalog.ErrChanged) {
					t.Fatalf("corrupt shared object: %v", err)
				}
				f.count("tracks", 0)
				f.count("user_library", 0)
				store.data[d.Key][100] ^= 1
				checkSharedObject(t, store, dir, audio)
				return
			}
			if tc.file == "info" {
				changeSharedFixture(t, dir, tc.file, tc.from, tc.to)
			}
			id, err := manualDownload(ctx, downloadProcessor(f, store), f.other, "https://music.youtube.com/watch?v=ABCDEFGHIJK")
			if err != nil {
				t.Fatal(err)
			}
			if checkSharedObject(t, store, dir, audio) != d.Key {
				t.Fatal("not the original Radio file")
			}
			source, _, err := db.NewPlayAlongRepository(f.db, "fixture").Get(ctx, f.other, id)
			if err != nil || source.StorageKey != d.Key || source.SHA256 != d.SHA256 {
				t.Fatalf("import did not bind verified Radio bytes: %v", err)
			}
			native, ok := source.NativeLyricSource()
			if ok != (tc.name == "public") {
				t.Fatalf("unexpected Radio-first lyric eligibility: %v", ok)
			}
			if ok {
				out, err := exec.CommandContext(ctx, "ffprobe", "-v", "error", "-select_streams", "a:0", "-show_entries", "stream=duration", "-of", "csv=p=0", filepath.Join(dir, "source.mp3")).Output()
				if err != nil {
					t.Fatal(err)
				}
				seconds, err := strconv.ParseFloat(strings.TrimSpace(string(out)), 64)
				if err != nil || native.DurationMS != int(seconds*1000+0.5) || native.Title != "Fixture" || native.Artist != "Fixture Artist" {
					t.Fatalf("lost measured or native facts: %+v, probe=%q", native, out)
				}
			}
		})
	}
}

func TestSharedDownloadDifferentUploadsWithIdenticalTags(t *testing.T) {
	f, store, dir, first := sharedDownloads(t)
	p := downloadProcessor(f, store)
	ctx := t.Context()
	a, err := manualDownload(ctx, p, f.account, sharedSource)
	if err != nil {
		t.Fatal(err)
	}
	key := checkSharedObject(t, store, dir, first)
	const other = "https://www.youtube.com/watch?v=ZYXWVUTSRQP"
	for _, name := range []string{"info", "yt-dlp"} {
		changeSharedFixture(t, dir, name, "ABCDEFGHIJK", "ZYXWVUTSRQP")
	}
	second := generateSharedAudio(t, dir, "d=36:seed=11")
	d, err := p.AcquireRadio(ctx, other, 36000)
	if err != nil || d.Key == key || bytes.Equal(first, second) || d.SHA256 != fmt.Sprintf("sha256:%x", sha256.Sum256(second)) {
		t.Fatalf("second upload not prepared independently: %v", err)
	}
	f.count("user_library", 1)
	b, err := manualDownload(ctx, p, f.other, other)
	if err != nil || a == b {
		t.Fatalf("Discover substituted the first upload: sameTrack=%t err=%v", a == b, err)
	}
	f.count("tracks WHERE id=$1 AND storage_key=$2 AND source_file_hash=$3 AND file_size_bytes=$4", 1, b, d.Key, d.SHA256, d.Size)
	f.count("tracks WHERE id=$1 AND storage_key=$2", 1, a, key)
	f.count("user_library WHERE user_id=$1 AND track_id=$2", 1, f.other, b)
	f.count("user_library WHERE user_id=$1 AND track_id=$2", 1, f.account, a)
	f.count("user_library", 2)
	pulls, err := os.ReadFile(filepath.Join(dir, "pulls"))
	if err != nil || string(pulls) != "xx" || store.puts != 2 || store.deletes != 0 || !bytes.Equal(store.data[d.Key], second) {
		t.Fatal("prepared upload was transferred again or replaced")
	}
}

func TestSharedDownloadUnsupportedRenditionsStayDistinct(t *testing.T) {
	// Mono is a valid Discover import but is not a stereo Radio master.
	checkUnsharedUploads(t, 36, "1")
}

func TestSharedDownloadLongUploadsStayDistinct(t *testing.T) {
	// Over ten minutes is permitted by Discover, but rejected by Radio
	// before a shared input is selected. Both originals must still survive.
	checkUnsharedUploads(t, 601, "2")
}

func checkUnsharedUploads(t *testing.T, seconds int, channels string) {
	t.Helper()
	f, store, dir, _ := sharedDownloads(t)
	for _, name := range []string{"info", "yt-dlp"} {
		changeSharedFixture(t, dir, name, `"duration":36`, fmt.Sprintf(`"duration":%d`, seconds))
	}
	p := downloadProcessor(f, store)
	ctx := t.Context()
	first := generateAudioChannels(t, dir, fmt.Sprintf("d=%d:seed=7", seconds), channels)
	a, err := manualDownload(ctx, p, f.account, sharedSource)
	if err != nil {
		t.Fatal(err)
	}
	key := checkSharedObject(t, store, dir, first)
	const other = "https://www.youtube.com/watch?v=ZYXWVUTSRQP"
	for _, name := range []string{"info", "yt-dlp"} {
		changeSharedFixture(t, dir, name, "ABCDEFGHIJK", "ZYXWVUTSRQP")
	}
	second := generateAudioChannels(t, dir, fmt.Sprintf("d=%d:seed=11", seconds), channels)
	b, err := manualDownload(ctx, p, f.other, other)
	if err != nil || b == a {
		t.Fatalf("different unshared uploads collapsed: sameTrack=%t err=%v", a == b, err)
	}
	again, err := manualDownload(ctx, p, f.other, other)
	if err != nil || again != b {
		t.Fatalf("same exact rendition did not deduplicate: %v", err)
	}
	if d, err := p.AcquireRadio(ctx, other, seconds*1000); err == nil || d.Key != "" || (channels == "1" && !errors.Is(err, catalog.ErrInvalid)) {
		t.Fatal("unsupported rendition became a Radio master")
	}
	f.count("song_downloads", 0)
	f.count("user_library", 2)
	f.count("user_library WHERE user_id=$1 AND track_id=$2", 1, f.account, a)
	f.count("user_library WHERE user_id=$1 AND track_id=$2", 1, f.other, b)
	f.count("tracks WHERE id=$1 AND storage_key=$2", 1, a, key)
	f.count("tracks WHERE id=$1 AND source_file_hash=$2 AND file_size_bytes=$3", 1, b, fmt.Sprintf("sha256:%x", sha256.Sum256(second)), len(second))
	if len(store.data) != 2 || store.deletes != 1 || !bytes.Equal(store.data[key], first) {
		t.Fatal("did not preserve exactly the two imported originals")
	}
}

func TestSharedDownloadDirectImportWithoutID(t *testing.T) {
	f, store, dir, _ := sharedDownloads(t)
	// Neither a Radio grant nor an upload ID is available. Both URLs deliver
	// the same file initially; later the second link changes rendition.
	changeSharedFixture(t, dir, "info", `"license":"cc-zero"`, `"license":"unknown"`)
	changeSharedFixture(t, dir, "yt-dlp", `"id":"ABCDEFGHIJK",`, "")
	p := downloadProcessor(f, store)
	get := func(source string) int64 {
		t.Helper()
		id, err := manualDownload(t.Context(), p, f.account, source)
		if err != nil {
			t.Fatal(err)
		}
		return id
	}
	const other = "https://www.youtube.com/watch?v=ZYXWVUTSRQP"
	a, b := get(sharedSource), get(other)
	changed := generateSharedAudio(t, dir, "d=36:seed=17")
	c := get(other)
	if a == b || b == c || a == c || c != get(other) {
		t.Fatal("direct import did not retain each distinct input and rendition")
	}
	f.count("tracks WHERE id=$1 AND source_file_hash=$2", 1, c, fmt.Sprintf("sha256:%x", sha256.Sum256(changed)))
	f.count("user_library WHERE user_id=$1", 3, f.account)
	f.count("song_downloads", 0)
}

func TestSharedDownloadReplayAfterMono(t *testing.T) {
	for _, who := range []string{"original", "foreign"} {
		t.Run(who, func(t *testing.T) {
			f, store, dir, _ := sharedDownloads(t)
			ctx := t.Context()
			mono := generateAudioChannels(t, dir, "d=36:seed=11", "1")
			job := download.DownloadJob{ID: uuid.NewString(), UserID: f.account.String(), URL: sharedSource, SourceType: "youtube"}
			process := func() error {
				return downloadProcessor(f, store).Process(ctx, &job, func(int) {})
			}
			if err := process(); err != nil || job.TrackID == nil {
				t.Fatalf("first mono import: %v", err)
			}
			first := *job.TrackID
			key := checkSharedObject(t, store, dir, mono)
			f.count("song_downloads", 0)

			// The worker lost its completion ACK. The provider now serves
			// stereo, eligible for a shared PUT under the same upload ID.
			generateSharedAudio(t, dir, "d=36:seed=17")
			job.TrackID, job.Status = nil, download.StatusQueued
			job.RetryCount++
			if who == "foreign" {
				job.UserID = f.other.String()
				if err := process(); !errors.Is(err, db.ErrImportReplayMismatch) || job.TrackID != nil {
					t.Fatalf("replayed as another listener: %v", err)
				}
			} else if err := process(); err != nil || job.TrackID == nil || *job.TrackID != first {
				t.Fatalf("retry did not preserve the original mono track: %v", err)
			}
			f.count("tracks", 1)
			f.count("user_library", 1)
			f.count("user_library WHERE user_id=$1 AND track_id=$2", 1, f.account, first)
			f.count("song_downloads WHERE put_pending OR upload_id IS NOT NULL", 0)
			f.mustExec(`UPDATE song_downloads SET hold_until=now()-interval '1 second'`)
			if err := sharedRadio(f, store).Sweep(ctx); err != nil {
				t.Fatal(err)
			}
			if len(store.data) != 1 || !bytes.Equal(store.data[key], mono) || store.puts != 2 || store.deletes != 1 {
				t.Fatal("did not collect only the losing stereo attempt")
			}
		})
	}
}

func TestSharedDownloadReplayAcrossEligibility(t *testing.T) {
	const allowed, denied = `"license":"cc-zero"`, `"license":"unknown"`
	for _, path := range []string{"gained", "lost", "cached", "cached-first"} {
		t.Run(path, func(t *testing.T) {
			f, store, dir, _ := sharedDownloads(t)
			ctx := t.Context()
			prime := func() {
				t.Helper()
				if _, err := manualDownload(ctx, downloadProcessor(f, store), f.other, sharedSource); err != nil {
					t.Fatal(err)
				}
			}
			switch path {
			case "gained", "cached":
				changeSharedFixture(t, dir, "info", allowed, denied)
			case "cached-first":
				prime()
			}
			job := download.DownloadJob{ID: uuid.NewString(), UserID: f.account.String(), URL: sharedSource, SourceType: "youtube"}
			run := func() int64 {
				t.Helper()
				if err := downloadProcessor(f, store).Process(ctx, &job, func(int) {}); err != nil || job.TrackID == nil {
					t.Fatalf("job did not finish: %v", err)
				}
				return *job.TrackID
			}
			first := run()
			if path == "lost" || path == "cached-first" {
				changeSharedFixture(t, dir, "info", allowed, denied)
			} else {
				changeSharedFixture(t, dir, "info", denied, allowed)
			}
			if path == "cached" {
				prime()
			}
			job.Status, job.TrackID = download.StatusQueued, nil
			job.RetryCount++
			if got := run(); got != first {
				t.Fatalf("same job changed track from %d to %d after eligibility changed", first, got)
			}
			f.count("user_library WHERE user_id=$1", 1, f.account)
			f.count("download_import_receipts WHERE job_id=$1 AND track_id=$2", 1, job.ID, first)
			f.count("song_downloads WHERE put_pending", 0)
			f.count("catalog_grants", 0)
			// A fresh shared PUT that lost to the earlier result is
			// sweepable. A cache hit still belongs to the other listener.
			f.mustExec(`UPDATE song_downloads SET hold_until=now()-interval '1 second'`)
			if err := sharedRadio(f, store).Sweep(ctx); err != nil {
				t.Fatal(err)
			}
			want := 1
			if path == "cached" {
				want++
			}
			f.count("tracks", want)
			if len(store.data) != want || store.puts-store.deletes != want {
				t.Fatal("a replay leaked an attempt or removed retained audio")
			}
		})
	}
}

func TestSharedDownloadUnsharedReplayScope(t *testing.T) {
	f, store, dir, _ := sharedDownloads(t)
	changeSharedFixture(t, dir, "info", `"license":"cc-zero"`, `"license":"unknown"`)
	changeSharedFixture(t, dir, "yt-dlp", `"id":"ABCDEFGHIJK",`, "")
	ctx := t.Context()
	first, err := manualDownload(ctx, downloadProcessor(f, store), f.account, sharedSource)
	if err != nil {
		t.Fatal(err)
	}
	// Even a job that initially deduplicated needs its own durable result.
	job := download.DownloadJob{ID: uuid.NewString(), UserID: f.account.String(), URL: sharedSource, SourceType: "youtube"}
	process := func(j *download.DownloadJob) error {
		return downloadProcessor(f, store).Process(ctx, j, func(int) {})
	}
	if err := process(&job); err != nil || job.TrackID == nil || *job.TrackID != first {
		t.Fatalf("first deduplication: %v", err)
	}
	generateSharedAudio(t, dir, "d=36:seed=17")
	other, err := manualDownload(ctx, downloadProcessor(f, store), f.account, sharedSource)
	if err != nil || other == first {
		t.Fatalf("independent changed rendition: %v", err)
	}
	job.TrackID = &other
	job.RetryCount++
	if err := process(&job); err != nil || job.TrackID == nil || *job.TrackID != first {
		t.Fatalf("retry followed incoming ID or replacement bytes: %v", err)
	}
	for _, alter := range []func(*download.DownloadJob){
		func(j *download.DownloadJob) { j.UserID = f.other.String() },
		func(j *download.DownloadJob) { j.URL = "https://www.youtube.com/watch?v=ZYXWVUTSRQP" },
	} {
		bad := job
		bad.TrackID = nil
		alter(&bad)
		if err := process(&bad); !errors.Is(err, db.ErrImportReplayMismatch) || bad.TrackID != nil {
			t.Fatal("accepted a different owner or input for a committed job")
		}
	}
	// The same request URL now resolves to a different provider upload.
	changeSharedFixture(t, dir, "yt-dlp", `"extractor_key":"Youtube"`, `"id":"ZYXWVUTSRQP","extractor_key":"Youtube"`)
	job.TrackID = nil
	if err := process(&job); !errors.Is(err, db.ErrImportReplayMismatch) || job.TrackID != nil {
		t.Fatalf("changed provider upload was not refused: %v", err)
	}
	f.count("download_import_receipts WHERE track_id=$1 AND user_id=$2", 2, first, f.account)
	f.count("user_library", 2)
	f.count("user_library WHERE user_id=$1", 0, f.other)
	f.count("song_downloads", 0)
	if len(store.data) != 2 || store.puts-store.deletes != 2 {
		t.Fatal("replay leaked an object")
	}
	f.mustExec(`DELETE FROM tracks WHERE id=$1`, first)
	f.count("download_import_receipts WHERE track_id=$1", 0, first)
	f.count("download_import_receipts WHERE track_id=$1", 1, other)
}

func TestSharedDownloadDisjointRoundedListing(t *testing.T) {
	f, store, dir, _ := sharedDownloads(t)
	changeSharedFixture(t, dir, "info", `"duration":36`, `"duration":21`)
	// 19,608 + 392 = 20,000: the upper bound touches, but does not enter,
	// the open interval for a 21-second listing.
	d, err := downloadProcessor(f, store).AcquireRadio(t.Context(), sharedSource, 19608)
	if !errors.Is(err, catalog.ErrChanged) || d.Key != "" {
		t.Fatalf("disjoint lengths passed preflight: %v", err)
	}
	if _, err := os.Stat(filepath.Join(dir, "pulls")); !os.IsNotExist(err) {
		t.Fatal("fetched a recording with disjoint lengths")
	}
}

func TestSharedDownloadPreciseMediaDuration(t *testing.T) {
	checkSharedDuration(t, 36, 35100, 35100, true)
}

func TestSharedDownloadRoundedMediaDuration(t *testing.T) {
	checkSharedDuration(t, 36, 35100, 35100, false)
}

func TestSharedDownloadShortRoundedListing(t *testing.T) {
	// Measured audio is within both the recording tolerance and the
	// rounding interval, even though the listing is a full second longer.
	checkSharedDuration(t, 21, 20100, 20000, false)
}

func checkSharedDuration(t *testing.T, listing, measuredMS, recordingMS int, precise bool) {
	t.Helper()
	for _, start := range []string{"radio", "discover"} {
		t.Run(start, func(t *testing.T) {
			f, store, dir, _ := sharedDownloads(t)
			for _, name := range []string{"info", "yt-dlp"} {
				changeSharedFixture(t, dir, name, `"duration":36`, fmt.Sprintf(`"duration":%d`, listing))
			}
			seconds := float64(measuredMS) / 1000
			if precise {
				changeSharedFixture(t, dir, "info", "/fixture\"", fmt.Sprintf("/fixture?dur=%.3f\"", seconds))
			}
			audio := generateSharedAudio(t, dir, fmt.Sprintf("d=%.3f:seed=7", seconds))
			p := downloadProcessor(f, store)
			ctx := t.Context()
			wantedMS := measuredMS
			radio := func() {
				t.Helper()
				d, err := p.AcquireRadio(ctx, sharedSource, recordingMS)
				if err != nil || !d.Matches(recordingMS) {
					t.Fatalf("Radio rejected the matching recording: %v", err)
				}
				if !precise {
					wantedMS = int(int64(d.Frames) * 1000 / int64(d.Rate))
				}
			}
			if start == "radio" {
				radio()
			}
			id, err := manualDownload(ctx, p, f.account, sharedSource)
			if err != nil {
				t.Fatalf("Discover rejected matching audio: %v", err)
			}
			radio()
			key := checkSharedObject(t, store, dir, audio)
			f.count("tracks WHERE id=$1 AND storage_key=$2 AND duration_ms=$3", 1, id, key, wantedMS)
			f.count("user_library", 1)
		})
	}
}

func TestSharedDownloadRoundingDoesNotAuthorizeDifferentAudio(t *testing.T) {
	for _, tc := range []struct {
		name, query, signal string
		ms                  int
	}{
		{"precise-listing", "?dur=36.000", "d=35.1:seed=7", 35100},
		{"short-audio", "", "d=34.5:seed=7", 34500},
		{"different-recording", "", "d=35.1:seed=7", 36000},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f, store, dir, _ := sharedDownloads(t)
			if tc.query != "" {
				changeSharedFixture(t, dir, "info", "/fixture\"", "/fixture"+tc.query+"\"")
			}
			generateSharedAudio(t, dir, tc.signal)
			d, err := downloadProcessor(f, store).AcquireRadio(t.Context(), sharedSource, tc.ms)
			if !errors.Is(err, catalog.ErrChanged) || d.Key != "" || store.puts != 0 {
				t.Fatalf("unrelated audio admitted: err=%v puts=%d", err, store.puts)
			}
			f.count("song_downloads", 0)
		})
	}
}

// The queue/lease tests supply already encoded generated signals. Publish
// these through the same durable claim as the real processor; don't put
// their bytes through the local catalog intake or a preview encoder.
func fixtureAcquirer(f *catalogFixture, store *householdStore, capture func(context.Context, string) ([]byte, error)) db.RadioAcquirer {
	if capture == nil {
		return nil
	}
	repo := db.NewTrackRepository(f.db)
	return func(ctx context.Context, key string, ms int) (catalog.Download, error) {
		var d catalog.Download
		data, err := capture(ctx, key)
		if err != nil {
			return d, err
		}
		d.Size, d.SHA256, d.BitrateKbps = int64(len(data)), fmt.Sprintf("sha256:%x", sha256.Sum256(data)), 128
		d.Rate, d.Frames, err = catalog.InspectDownload(data, d.SHA256)
		if err != nil || !d.Matches(ms) {
			return d, catalog.ErrInvalid
		}
		claim, writer, err := repo.ClaimDownload(ctx, uuid.New())
		if err != nil || !writer {
			return d, fmt.Errorf("fixture claim: %v", err)
		}
		d.Key = claim.Key
		if err := repo.BeginDownloadPut(ctx, d); err != nil {
			return d, err
		}
		if err := (sharedStore{store}).PutDownloadObject(ctx, d.Key, bytes.NewReader(data), d.Size, "audio/mpeg"); err != nil {
			return d, err
		}
		if err := d.Verify(ctx, store); err != nil {
			return d, err
		}
		return d, repo.CompleteDownload(ctx, d)
	}
}

func sharedRadio(f *catalogFixture, store sharedStore) *db.RadioPool {
	lookup := func(_ context.Context, rec catalog.Record) ([]catalog.Source, bool) {
		link, _ := catalog.Link(rec.MBID, sharedSource, true)
		return []catalog.Source{link}, false
	}
	pool := db.NewRadioPool(f.db, nil, store, lookup, downloadProcessor(f, store).AcquireRadio)
	f.router.catalog.Pool = pool
	return pool
}

func waitDownloads(t *testing.T, dir, name, expected string) {
	t.Helper()
	deadline := time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) {
		if got, _ := os.ReadFile(filepath.Join(dir, name)); string(got) == expected {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("missing download event %s=%s", name, expected)
}

func assertRadioCharge(t *testing.T, f *catalogFixture, want int) {
	t.Helper()
	raw, err := f.db.RadioStatus(t.Context())
	var status struct {
		Bytes *int `json:"cachedBytes"`
	}
	if err != nil || json.Unmarshal(raw, &status) != nil || status.Bytes == nil || *status.Bytes != want {
		t.Fatalf("radio-status must agree with temporary storage admission, want %d: %s, %v", want, raw, err)
	}
}

func TestSharedRadioAndDiscover(t *testing.T) {
	for _, order := range []string{"radio-first", "discover-first", "overlap"} {
		t.Run(order, func(t *testing.T) {
			f, store, dir, audio := sharedDownloads(t)
			ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
			defer cancel()
			pool := sharedRadio(f, store)
			song := catalogSong(uuid.NewString(), "Fixture")
			prefix := "recordings/" + song.MBID + "/"
			var imported int64
			manual := func() error {
				var err error
				imported, err = manualDownload(ctx, downloadProcessor(f, store), f.other, "https://music.youtube.com/watch?v=ABCDEFGHIJK")
				return err
			}
			hold := filepath.Join(dir, "hold")
			switch order {
			case "discover-first":
				if err := manual(); err != nil {
					t.Fatal(err)
				}
				f.count("catalog_grants", 0)
			case "overlap":
				if err := os.WriteFile(hold, nil, 0600); err != nil {
					t.Fatal(err)
				}
			}
			id := offerSongs(t, f, pool, f.account, song)[0]
			stream := prefix + "stream?sourceId=" + id
			stop := pool.Start(ctx)
			defer stop()
			if order == "overlap" {
				waitDownloads(t, dir, "pulls", "x") // lookahead, before any stream request
				f.count("user_library", 0)
				f.count("tracks", 0)
				f.count("catalog_grants", 0)
				f.count("song_downloads WHERE source_file_hash IS NULL", 1)
				joined := make(chan error, 1)
				go func() { joined <- manual() }()
				waitDownloads(t, dir, "probes", "pp")
				if err := os.Remove(hold); err != nil {
					t.Fatal(err)
				}
				if err := <-joined; err != nil {
					t.Fatal(err)
				}
			}
			response := f.request(f.account, stream, nil, 200, nil)
			if !bytes.Equal(response.Body.Bytes(), audio) || response.Header().Get("X-SoundQ-Source-Id") != id {
				t.Fatal("Radio did not return the exact full-quality download")
			}
			if order == "radio-first" {
				f.count("tracks", 0)
				f.count("user_library", 0)
				assertRadioCharge(t, f, len(audio))
				if err := manual(); err != nil {
					t.Fatal(err)
				}
			}
			key := checkSharedObject(t, store, dir, audio)
			assertRadioCharge(t, f, 0)
			f.count("user_library", 1)
			f.count("user_library WHERE user_id=$1 AND track_id=$2 AND catalog_source_id IS NULL", 1, f.other, imported)
			f.count("tracks WHERE storage_key=$1 AND id=$2 AND source_type='youtube' AND play_along_lyric_source IS NOT NULL", 1, key, imported)
			f.count("catalog_grants WHERE storage_key=$1 AND source_id=$2 AND track_id IS NULL", 1, key, id)
			f.count("song_downloads WHERE storage_key=$1 AND recording_id=$2", 1, key, song.MBID)
			f.request(f.other, stream, nil, 404, nil)
			f.request(f.other, prefix+"save", catalog.Save{SourceID: id}, 404, nil)
			var save catalog.Receipt
			f.request(f.account, prefix+"save", map[string]any{"sourceId": id, "like": true}, 200, &save)
			f.count("tracks WHERE id=$1 AND storage_key=$2 AND source_type='catalog' AND play_along_lyric_source IS NULL", 1, save.TrackID, key)
			f.count("user_library WHERE user_id=$1 AND track_id=$2 AND catalog_source_id=$3", 1, f.account, save.TrackID, id)
			f.count("user_library WHERE user_id=$1 AND track_id=$2", 0, f.other, save.TrackID)
			f.count("track_favorites WHERE user_id=$1 AND track_id=$2", 1, f.account, save.TrackID)
			f.mustExec(`UPDATE song_downloads SET hold_until=now()-interval '1 second'`)
			f.mustExec(`UPDATE radio_origins SET expires_at=now()-interval '1 second'`)
			if err := pool.Sweep(ctx); err != nil {
				t.Fatal(err)
			}
			f.request(f.account, stream, nil, 404, nil)
			f.count("user_library", 2)
			checkSharedObject(t, store, dir, audio)
		})
	}
}

type keptAnalysis chan analyzer.Request

func (calls keptAnalysis) Analyze(ctx context.Context, request analyzer.Request) (*analyzer.Result, error) {
	calls <- request
	return analyzer.NewFixtureClient("").Analyze(ctx, request)
}

func TestSharedKeepSchedulesOnlyCommittedAudio(t *testing.T) {
	f, store, dir, audio := sharedDownloads(t)
	calls := make(keptAnalysis, 4)
	p := processor.New(&processor.ProcessorConfig{
		TrackRepo: db.NewTrackRepository(f.db), AnalysisRepo: db.NewAnalysisRepository(f.db), AnalyzerClient: calls, Storage: store,
	})
	defer func() {
		if err := p.Shutdown(t.Context()); err != nil {
			t.Error(err)
		}
	}()
	f.router.catalog.AnalyzeKeptSong = p.AnalyzeKeptSong
	pool := sharedRadio(f, store)
	song := catalogSong(uuid.NewString(), "Fixture")
	id := offerSongs(t, f, pool, f.account, song)[0]
	stop := pool.Start(t.Context())
	defer stop()
	prefix := "recordings/" + song.MBID + "/"
	f.request(f.account, prefix+"stream?sourceId="+id, nil, 200, nil)
	key := checkSharedObject(t, store, dir, audio)
	f.request(f.account, prefix+"save", catalog.Save{SourceID: id, PlaylistID: 12345678}, 404, nil)
	f.count("track_analysis", 0)
	f.count("user_library", 0)
	var saved catalog.Receipt
	f.request(f.account, prefix+"save", catalog.Save{SourceID: id}, 200, &saved)
	f.count("track_analysis WHERE track_id=$1", 1, saved.TrackID)
	f.count("tracks WHERE id=$1 AND storage_key=$2", 1, saved.TrackID, key)
	select {
	case req := <-calls:
		if req.StorageKey != key || req.TrackID != saved.TrackID || req.SourceURL != "" || req.DurationMs != song.DurationMS {
			t.Fatalf("wrong analysis request for saved audio: %+v", req)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("Keep did not dispatch analysis")
	}
	f.request(f.account, prefix+"save", catalog.Save{SourceID: id}, 200, nil)
	if ids := offerSongs(t, f, pool, f.other, song); len(ids) != 1 || ids[0] != id {
		t.Fatal("missing second listener's offer")
	}
	f.request(f.other, prefix+"save", catalog.Save{SourceID: id}, 200, nil)
	if err := p.Shutdown(t.Context()); err != nil {
		t.Fatal(err)
	}
	if len(calls) != 0 {
		t.Fatal("duplicate analysis of the same kept track")
	}
	f.count("track_analysis", 1)
	checkSharedObject(t, store, dir, audio)
}

// Return an error after accepting every byte, as when a PUT response is
// lost. Time alone is not proof that a writer has stopped at the store.
type lostDownloadAck struct{ sharedStore }

func (s lostDownloadAck) PutDownloadObject(ctx context.Context, key string, r io.Reader, n int64, mime string) error {
	if err := s.sharedStore.PutDownloadObject(ctx, key, r, n, mime); err != nil {
		return err
	}
	return io.ErrUnexpectedEOF
}

func TestSharedDownloadLostPutAck(t *testing.T) {
	f, store, dir, audio := sharedDownloads(t)
	ctx := t.Context()
	p := processor.New(&processor.ProcessorConfig{TrackRepo: db.NewTrackRepository(f.db), Storage: lostDownloadAck{store}})
	if d, err := p.AcquireRadio(ctx, sharedSource, 36000); err == nil || d.Key != "" {
		t.Fatal("published after lost PUT acknowledgement")
	}
	uncertain := checkSharedObject(t, store, dir, audio)
	f.count("song_downloads WHERE storage_key=$1 AND upload_id IS NULL AND source_file_hash IS NULL AND put_pending AND file_size_bytes=$2", 1, uncertain, len(audio))
	f.mustExec(`UPDATE song_downloads SET hold_until=now()-interval '2 hours'`)
	pool := sharedRadio(f, store)
	if err := pool.Sweep(ctx); err != nil {
		t.Fatal(err)
	}
	if key := checkSharedObject(t, store, dir, audio); key != uncertain {
		t.Fatal("forgot uncertain object")
	}
	var kept string
	id, err := manualDownload(ctx, downloadProcessor(f, store), f.other, sharedSource)
	if err != nil {
		t.Fatal(err)
	}
	if err := f.db.QueryRow(`SELECT storage_key FROM tracks WHERE id=$1`, id).Scan(&kept); err != nil || kept == uncertain {
		t.Fatal("reused a key without acknowledgement")
	}
	f.mustExec(`UPDATE song_downloads SET hold_until=now()-interval '2 hours'`)
	if err := pool.Sweep(ctx); err != nil {
		t.Fatal(err)
	}
	f.count("catalog_grants", 0)
	f.count("user_library", 1)
	assertRadioCharge(t, f, len(audio))
	store.Lock()
	defer store.Unlock()
	if store.puts != 2 || store.deletes != 0 || !bytes.Equal(store.data[kept], audio) || !bytes.Equal(store.data[uncertain], audio) {
		t.Fatal("collector released either the committed key or an uncertain PUT")
	}
}

func TestSharedDownloadRequiresSameEligibleUpload(t *testing.T) {
	f, store, dir, audio := sharedDownloads(t)
	ctx := t.Context()
	p := downloadProcessor(f, store)
	path := filepath.Join(dir, "info")
	info, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	assertRefused := func(source string, duration int) {
		t.Helper()
		if d, err := p.AcquireRadio(ctx, source, duration); err == nil || d.Key != "" {
			t.Fatal("ineligible source admitted")
		}
	}
	assertRefused(sharedSource+"&list=extra", 36000)
	assertRefused(sharedSource, 90000)
	if _, err := os.Stat(filepath.Join(dir, "pulls")); !os.IsNotExist(err) {
		t.Fatal("transferred an unrelated recording")
	}
	if _, err := p.AcquireRadio(ctx, sharedSource, 36000); err != nil {
		t.Fatal(err)
	}
	// A warm file is not evidence of current eligibility.
	for _, pair := range [][2]string{{"cc-zero", "unknown"}, {"public", "unlisted"}, {"ABCDEFGHIJK", "KJIHGFEDCBA"}, {"r1.googlevideo.com", "localhost"}} {
		if err := os.WriteFile(path, bytes.ReplaceAll(info, []byte(pair[0]), []byte(pair[1])), 0600); err != nil {
			t.Fatal(err)
		}
		assertRefused(sharedSource, 36000)
	}
	if err := os.WriteFile(path, info, 0600); err != nil {
		t.Fatal(err)
	}
	f.mustExec(`UPDATE radio_origins SET expires_at=now()-interval '1 second'`)
	assertRefused(sharedSource, 36000)
	checkSharedObject(t, store, dir, audio)
	f.count("tracks", 0)
	f.count("catalog_grants", 0)
}

func TestSharedDownloadExpiredConsumerCannotBind(t *testing.T) {
	f, store, dir, audio := sharedDownloads(t)
	ctx := t.Context()
	d, err := downloadProcessor(f, store).AcquireRadio(ctx, sharedSource, 36000)
	if err != nil {
		t.Fatal(err)
	}
	pool := sharedRadio(f, store)
	if err := pool.Sweep(ctx); err != nil {
		t.Fatal(err)
	}
	checkSharedObject(t, store, dir, audio)
	f.mustExec(`UPDATE song_downloads SET hold_until=now()-interval '1 second'`)
	if err := pool.Sweep(ctx); err != nil {
		t.Fatal(err)
	}
	f.count("song_downloads", 0)
	if store.deletes != 1 || len(store.data) != 0 {
		t.Fatal("unused full download survived retirement")
	}
	_, _, err = db.NewTrackRepository(f.db).CreateTrackFromMetadata(ctx, "Fixture Artist", "Fixture", "", 36000,
		db.WithSource(sharedSource, "youtube"), db.WithDownloadStorage(d.Key, d.SHA256, d.Size), db.WithSharedDownload())
	if err == nil {
		t.Fatal("a paused consumer adopted a retired file")
	}
	f.count("tracks", 0)
}

func fillTemporaryStorage(f *catalogFixture) {
	f.mustExec(`INSERT INTO song_downloads(storage_key,hold_until,file_size_bytes,put_pending)
 SELECT 'download-source/v1/'||gen_random_uuid()||'.mp3',now()+interval '1 hour',10000000,true FROM generate_series(1,1000)`)
}

func TestSharedDownloadPressureKeepsExactUploads(t *testing.T) {
	f, store, dir, first := sharedDownloads(t)
	fillTemporaryStorage(f)
	ctx := t.Context()
	calls := make(keptAnalysis, 4)
	p := processor.New(&processor.ProcessorConfig{
		TrackRepo: db.NewTrackRepository(f.db), LibraryRepo: db.NewLibraryRepository(f.db),
		AnalysisRepo: db.NewAnalysisRepository(f.db), AnalyzerClient: calls, Storage: store,
	})
	defer func() {
		if err := p.Shutdown(ctx); err != nil {
			t.Error(err)
		}
	}()
	a, err := manualDownload(ctx, p, f.account, sharedSource)
	if err != nil {
		t.Fatal(err)
	}
	key := checkSharedObject(t, store, dir, first)
	const other = "https://www.youtube.com/watch?v=ZYXWVUTSRQP"
	for _, name := range []string{"info", "yt-dlp"} {
		changeSharedFixture(t, dir, name, "ABCDEFGHIJK", "ZYXWVUTSRQP")
	}
	second := generateSharedAudio(t, dir, "d=36:seed=11")
	b, err := manualDownload(ctx, p, f.other, other)
	if err != nil || a == b {
		t.Fatalf("Discover substituted the first upload under pressure: sameTrack=%t err=%v", a == b, err)
	}
	d, err := p.AcquireRadio(ctx, other, 36000)
	if err != nil || d.Key == key || d.SHA256 != fmt.Sprintf("sha256:%x", sha256.Sum256(second)) || !bytes.Equal(store.data[d.Key], second) {
		t.Fatalf("Radio could not reuse the retained second upload: %v", err)
	}
	f.count("tracks WHERE id=$1 AND storage_key=$2 AND source_file_hash=$3 AND file_size_bytes=$4", 1, b, d.Key, d.SHA256, len(second))
	f.count("user_library WHERE user_id=$1 AND track_id=$2", 1, f.account, a)
	f.count("user_library WHERE user_id=$1 AND track_id=$2", 1, f.other, b)
	f.count("user_library", 2)
	f.count("catalog_grants", 0)
	assertRadioCharge(t, f, 10_000_000_000)
	pulls, err := os.ReadFile(filepath.Join(dir, "pulls"))
	if err != nil || string(pulls) != "xx" || store.puts != 2 || store.deletes != 0 {
		t.Fatal("retained audio was downloaded again or discarded")
	}
	want := map[int64]string{a: key, b: d.Key}
	for len(want) > 0 {
		select {
		case req := <-calls:
			if want[req.TrackID] != req.StorageKey || req.StorageKey == "" {
				t.Fatal("analysis was not bound to the selected upload")
			}
			delete(want, req.TrackID)
		case <-time.After(5 * time.Second):
			t.Fatal("analysis missing for a retained upload")
		}
	}
}

func TestSharedDownloadPressureCanceledBeforeBind(t *testing.T) {
	f, store, dir, audio := sharedDownloads(t)
	fillTemporaryStorage(f)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	job := &download.DownloadJob{ID: uuid.NewString(), UserID: f.account.String(), URL: sharedSource, SourceType: "youtube"}
	err := downloadProcessor(f, store).Process(ctx, job, func(progress int) {
		if progress == 50 {
			f.count("song_downloads WHERE upload_id IS NOT NULL AND put_pending AND source_file_hash IS NULL", 1)
			cancel()
		}
	})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("expected cancellation after the acknowledged write: %v", err)
	}
	key := checkSharedObject(t, store, dir, audio)
	f.count("song_downloads WHERE storage_key=$1 AND upload_id IS NULL AND NOT put_pending AND source_file_hash IS NULL", 1, key)
	f.count("tracks", 0)
	f.count("user_library", 0)
	assertRadioCharge(t, f, 10_000_000_000+len(audio))
	f.mustExec(`UPDATE song_downloads SET hold_until=now()-interval '1 second' WHERE storage_key=$1`, key)
	if err := sharedRadio(f, store).Sweep(t.Context()); err != nil {
		t.Fatal(err)
	}
	assertRadioCharge(t, f, 10_000_000_000)
	if store.deletes != 1 || len(store.data) != 0 {
		t.Fatal("abandoned import was not collected")
	}
}

func TestSharedDownloadPressureDoesNotBlockDiscover(t *testing.T) {
	f, store, _, audio := sharedDownloads(t)
	ctx := t.Context()
	p := downloadProcessor(f, store)
	fillTemporaryStorage(f)
	if _, err := p.AcquireRadio(ctx, sharedSource, 36000); !errors.Is(err, catalog.ErrUnavailable) || store.puts != 0 {
		t.Fatalf("temporary budget bypass: err=%v puts=%d", err, store.puts)
	}
	id, err := manualDownload(ctx, p, f.account, sharedSource)
	if err != nil {
		t.Fatal(err)
	}
	f.count("user_library WHERE user_id=$1 AND track_id=$2", 1, f.account, id)
	f.count("song_downloads WHERE put_pending AND source_file_hash IS NULL", 1000)
	f.count("song_downloads", 1001)
	f.count("song_downloads d JOIN tracks t USING(storage_key) WHERE t.id=$1 AND d.source_file_hash=t.source_file_hash", 1, id)
	assertRadioCharge(t, f, 10_000_000_000)
	f.count("catalog_grants", 0)
	if store.puts != 1 || len(store.data) != 1 {
		t.Fatal("wrong number of private objects")
	}
	for key, data := range store.data {
		f.count("tracks WHERE storage_key=$1 AND id=$2", 1, key, id)
		if !bytes.Equal(data, audio) {
			t.Fatal("modified private import")
		}
	}
}

func TestSharedDownloadNewApprovalKeepsOnlyMatchingRecording(t *testing.T) {
	f, store, dir, audio := sharedDownloads(t)
	pool := sharedRadio(f, store)
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	stop := pool.Start(ctx)
	defer stop()
	song := catalogSong(uuid.NewString(), "Fixture")
	prefix := "recordings/" + song.MBID + "/"
	first := offerSongs(t, f, pool, f.account, song)[0]
	old := prefix + "stream?sourceId=" + first
	f.request(f.account, old, nil, 200, nil)
	var saved catalog.Receipt
	f.request(f.account, prefix+"save", catalog.Save{SourceID: first}, 200, &saved)
	var origin string
	if err := f.db.QueryRow(`SELECT id FROM radio_origins WHERE provider='youtube' AND enabled`).Scan(&origin); err != nil {
		t.Fatal(err)
	}
	if err := f.db.DisconnectRadio(ctx, origin); err != nil {
		t.Fatal(err)
	}
	if _, err := f.db.ConnectRadio(ctx, "youtube", "new approval", time.Now().Add(time.Hour)); err != nil {
		t.Fatal(err)
	}
	wrong := catalogSong(uuid.NewString(), "Same length")
	other := offerSongs(t, f, pool, f.other, wrong)[0]
	if err := pool.Await(ctx, f.other, wrong.MBID, other); !errors.Is(err, catalog.ErrNotFound) {
		t.Fatalf("second recording reused the upload: %v", err)
	}
	next := offerSongs(t, f, pool, f.other, song)[0]
	if first == next {
		t.Fatal("reissued withdrawn grant")
	}
	f.request(f.account, old, nil, 404, nil)
	f.request(f.other, prefix+"stream?sourceId="+next, nil, 200, nil)
	key := checkSharedObject(t, store, dir, audio)
	f.count("catalog_grants WHERE storage_key=$1 AND revoked_at IS NOT NULL AND track_id=$2", 1, key, saved.TrackID)
	f.count("catalog_grants WHERE storage_key=$1 AND revoked_at IS NULL AND track_id IS NULL", 1, key)
	f.count("user_library", 1)
}
