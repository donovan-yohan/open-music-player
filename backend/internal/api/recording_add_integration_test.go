package api

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/google/uuid"
	redislib "github.com/redis/go-redis/v9"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/discovery"
	"github.com/openmusicplayer/backend/internal/download"
	"github.com/openmusicplayer/backend/internal/logger"
	"github.com/openmusicplayer/backend/internal/matcher"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
	"github.com/openmusicplayer/backend/internal/processor"
	"github.com/openmusicplayer/backend/internal/radio"
	"github.com/openmusicplayer/backend/internal/search"
)

const (
	popOff        = "04894c82-6127-463c-85d2-e3ef9965c513"
	whyKiiiKiii   = "6555cfde-b3c4-45f9-9c9c-3e7dffe3eff6"
	digitalIssue  = "2025d2a5-4cc6-4f17-aedf-39a8823cb398"
	albumCover    = "https://coverartarchive.org/release-group/" + whyKiiiKiii + "/front-250"
	editionCover  = "https://coverartarchive.org/release/" + digitalIssue + "/front-250"
	libraryFields = "library?fields=title,artist,album,cover_art_url,artwork_url,artwork_kind,mb_recording_id,mb_verified,recording_mbid,release_group_mbid,release_mbid,disc_number,track_number,has_metadata_override,source_url,metadata_provenance"
)

// addFake stands in for yt-dlp: searches, single reads and transfers all come
// from files next to it, so nothing reaches a provider.
const addFake = `#!/bin/sh
set -eu
root=${0%/*}
prev=''; out=''; flat=''; single=''; last=''
for arg do
  [ "$prev" = -o ] && out="$arg"
  [ "$arg" = --flat-playlist ] && flat=1
  [ "$arg" = --dump-single-json ] && single=1
  prev="$arg"; last="$arg"
done
if [ -n "$flat" ]; then
  case "$last" in ytsearch*) surface=youtube;; scsearch*) surface=soundcloud;; *) surface=music;; esac
  if [ -f "$root/$surface.held" ]; then while [ -f "$root/$surface.held" ]; do sleep 0.05; done; sleep 0.3; fi
  if [ -f "$root/$surface.down" ]; then exit 1; fi
  if [ -f "$root/$surface.bot" ]; then echo "ERROR: [youtube] x: Sign in to confirm you’re not a bot. Use --cookies" >&2; exit 1; fi
  if [ -f "$root/$surface.jsonl" ]; then cat "$root/$surface.jsonl"; fi
  exit 0
fi
id=${last##*[=/]}
if [ -z "$single" ]; then echo "$id" >> "$root/attempts"; fi
if [ -f "$root/$id.protected" ]; then echo null; echo "ERROR: [soundcloud] 1: This video is DRM protected" >&2; exit 1; fi
if [ -f "$root/$id.bot" ]; then echo null; echo "ERROR: [youtube] $id: Sign in to confirm you’re not a bot. Use --cookies" >&2; exit 1; fi
if [ -n "$single" ] && [ -f "$root/$id.stuck" ]; then exec sleep 30; fi
if [ -n "$single" ]; then cat "$root/$id.json"; exit 0; fi
while [ -f "$root/$id.held" ]; do sleep 0.05; done
if [ -f "$root/$id.flaky" ]; then rm "$root/$id.flaky"; exit 1; fi
echo "$id" >> "$root/transfers"
base="${out%.*}"
cp "$root/$id.mp3" "$base.mp3"
cp "$root/$id.json" "$base.info.json"
`

type addFixture struct {
	*catalogFixture
	dir     string
	store   *householdStore
	redis   string
	busy    atomic.Bool // MusicBrainz answers 503
	add     *RecordingAddHandlers
	workers *download.Service
	logs    *lockedBuffer
}

type lockedBuffer struct {
	sync.Mutex
	bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.Lock()
	defer b.Unlock()
	return b.Buffer.Write(p)
}

type addTransport func(*http.Request) (*http.Response, error)

func (f addTransport) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func newAddFixture(t *testing.T) *addFixture {
	t.Helper()
	redisURL := os.Getenv("OMP_MANUAL_SYNC_REDIS_URL")
	if u, err := url.Parse(redisURL); redisURL == "" {
		t.Skip("set OMP_MANUAL_SYNC_REDIS_URL to run the add-a-recording tests")
	} else if err != nil || u.Hostname() != "127.0.0.1" && u.Hostname() != "localhost" || u.Path != "/15" {
		t.Fatal("explicit loopback fixture Redis database 15 required")
	}
	f := &addFixture{catalogFixture: newCatalogFixture(t, CatalogOptions{}), dir: t.TempDir(), store: &householdStore{data: map[string][]byte{}}, redis: redisURL, logs: &lockedBuffer{}}
	log.SetOutput(f.logs)
	t.Cleanup(func() { log.SetOutput(os.Stderr) })
	if err := os.WriteFile(filepath.Join(f.dir, "yt-dlp"), []byte(addFake), 0o700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", f.dir+string(os.PathListSeparator)+os.Getenv("PATH"))
	f.db.SetMaxOpenConns(12) // let concurrent requests really overlap
	f.forgetRedis()
	music := musicbrainz.NewClientWithTransport(nil, addTransport(func(r *http.Request) (*http.Response, error) {
		name := map[string]string{"/ws/2/recording/" + popOff: "recording-pop-off-pop-off.json", "/ws/2/release/" + digitalIssue: "release-whykiiikiii.json"}[r.URL.Path]
		if f.busy.Load() || name == "" {
			status := http.StatusNotFound
			if f.busy.Load() {
				status = http.StatusServiceUnavailable
			}
			return &http.Response{StatusCode: status, Header: http.Header{}, Body: io.NopCloser(strings.NewReader("{}")), Request: r}, nil
		}
		body, err := os.ReadFile(filepath.Join("..", "musicbrainz", "testdata", name))
		return &http.Response{StatusCode: http.StatusOK, Header: http.Header{}, Body: io.NopCloser(bytes.NewReader(body)), Request: r}, err
	}))
	ingestion := db.NewSourceSelectionIngestion(f.db, db.NewSourceSelectionRepository(f.db))
	f.add = &RecordingAddHandlers{Music: music, Uploads: discovery.NewDefaultService(), Downloads: ingestion}
	f.restart()
	tracks, library := db.NewTrackRepository(f.db), db.NewLibraryRepository(f.db)
	service := auth.NewService(nil, nil, string(f.key))
	f.router = NewRouterWithConfig(&RouterConfig{
		Logger:       logger.New(&logger.Config{Level: logger.LevelDebug, Output: f.logs}),
		AuthHandlers: auth.NewHandlers(service), AuthService: service, Catalog: NewCatalogHandlers(CatalogOptions{Repository: f.repo, Objects: f.objects}),
		SearchHandlers:  search.NewHandlersWithMetadataOverrides(tracks, db.NewTrackMetadataOverrideRepository(f.db)),
		LibraryHandlers: NewLibraryHandlers(tracks, library), MatcherHandlers: matcher.NewHandler(nil, tracks),
		TrackOverrideHandlers: NewTrackMetadataOverrideHandlers(db.NewTrackMetadataOverrideRepository(f.db), library),
		DownloadHandlers:      NewDownloadHandlers(f.workers, ingestion), RecordingAdd: f.add,
	})
	return f
}

func (f *addFixture) forgetRedis() {
	f.t.Helper()
	opts, err := redislib.ParseURL(f.redis)
	if err != nil {
		f.t.Fatal(err)
	}
	client := redislib.NewClient(opts)
	defer client.Close()
	if err := client.FlushDB(f.t.Context()).Err(); err != nil {
		f.t.Fatal(err)
	}
}

// restart builds the queue and its worker again, without starting them.
func (f *addFixture) restart() {
	f.t.Helper()
	p := processor.New(&processor.ProcessorConfig{TrackRepo: db.NewTrackRepository(f.db), LibraryRepo: db.NewLibraryRepository(f.db), Storage: sharedStore{f.store}})
	workers, err := download.NewService(&download.ServiceConfig{RedisURL: f.redis, WorkerCount: 1, MaxRetries: 2}, p.Process, db.NewSourceSelectionDownloadLifecycle(f.db))
	if err != nil {
		f.t.Fatal(err)
	}
	f.t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = workers.Stop(ctx)
	})
	f.workers, f.add.Queue = workers, workers
}

// run starts the workers the way the server does after a boot.
func (f *addFixture) run() {
	f.t.Helper()
	if _, err := db.NewSourceSelectionDownloadLifecycle(f.db).RecoverAndStart(f.t.Context(), f.workers, nil, 0); err != nil {
		f.t.Fatal(err)
	}
}

// upload gives one fake upload its own audio and the provider's facts.
func (f *addFixture) upload(id string, seconds float64, facts map[string]any) string {
	f.t.Helper()
	pitch := 200
	for _, r := range id {
		pitch += int(r)
	}
	if out, err := exec.CommandContext(f.t.Context(), "ffmpeg", "-v", "error", "-f", "lavfi", "-i", fmt.Sprintf("sine=frequency=%d:sample_rate=22050", pitch),
		"-t", fmt.Sprint(seconds), "-c:a", "libmp3lame", filepath.Join(f.dir, id+".mp3")).CombinedOutput(); err != nil {
		f.t.Fatalf("generate audio: %v %s", err, out)
	}
	row := map[string]any{
		"id": id, "extractor_key": "Youtube", "webpage_url": "https://www.youtube.com/watch?v=" + id, "duration": seconds,
		"title": "[4K] FANCAM 260815 random channel reupload", "artist": "Wrong Artist", "album": "Wrong Album", "uploader": "someone",
		"thumbnail": "https://i.ytimg.com/vi/" + id + "/wrong.jpg",
	}
	for key, value := range facts {
		row[key] = value
	}
	data, err := json.Marshal(row)
	if err != nil {
		f.t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(f.dir, id+".json"), append(data, '\n'), 0o600); err != nil {
		f.t.Fatal(err)
	}
	return row["webpage_url"].(string)
}

// soundcloud gives one fake SoundCloud upload its audio and facts.
func (f *addFixture) soundcloud(slug, title, uploader string) string {
	return f.upload(slug, 141.3, map[string]any{
		"extractor_key": "Soundcloud", "webpage_url": "https://soundcloud.com/label/" + slug, "title": title, "uploader": uploader, "artist": nil, "album": nil,
	})
}

func (f *addFixture) surface(name string, ids ...string) {
	f.t.Helper()
	var rows []byte
	for _, id := range ids {
		row, err := os.ReadFile(filepath.Join(f.dir, id+".json"))
		if err != nil {
			f.t.Fatal(err)
		}
		rows = append(rows, row...)
	}
	if err := os.WriteFile(filepath.Join(f.dir, name+".jsonl"), rows, 0o600); err != nil {
		f.t.Fatal(err)
	}
}

func (f *addFixture) mark(name string) {
	f.t.Helper()
	if err := os.WriteFile(filepath.Join(f.dir, name), nil, 0o600); err != nil {
		f.t.Fatal(err)
	}
}

func (f *addFixture) transfers() []string { return f.recorded("transfers") }

func (f *addFixture) recorded(name string) []string {
	data, _ := os.ReadFile(filepath.Join(f.dir, name))
	return strings.Fields(string(data))
}

func (f *addFixture) uploads(query string) recordingUploadsResponse {
	f.t.Helper()
	w := f.send(f.account, "catalog/recordings/"+popOff+"/uploads"+query, nil)
	var out recordingUploadsResponse
	if err := json.Unmarshal(w.Body.Bytes(), &out); err != nil || w.Code != http.StatusOK {
		f.t.Fatalf("uploads%s = %d %s", query, w.Code, w.Body)
	}
	return out
}

func (f *addFixture) jobs() int {
	f.t.Helper()
	var rows int
	if err := f.db.QueryRow(`SELECT count(*) FROM download_jobs`).Scan(&rows); err != nil {
		f.t.Fatal(err)
	}
	return rows
}

// index mounts a metadata index that holds only the fixture song, under title,
// and returns the song's reference.
func (f *addFixture) index(title string) string {
	f.t.Helper()
	path := filepath.Join(f.t.TempDir(), "index.sqlite")
	row := catalog.Record{Identity: catalog.Identity{
		Kind: catalog.Song, MBID: popOff, Title: title, Artist: "KiiiKiii", ArtistMBIDs: []string{"bdbc7927-6ff5-4a64-a2dd-9756323008e1"},
		Album: "WhyKiiiKiii", AlbumMBID: whyKiiiKiii, DurationMS: 141285,
	}, Credits: []string{"KiiiKiii"}}
	if _, err := metadataindex.Build(f.t.Context(), path, bytes.NewReader(catalogtest.Feed(0, 1, row))); err != nil {
		f.t.Fatal(err)
	}
	index, err := metadataindex.Open(f.t.Context(), path)
	if err != nil {
		f.t.Fatal(err)
	}
	f.t.Cleanup(func() { _ = index.Close() })
	page, err := index.SourceSearch(f.t.Context(), catalog.Song, title, 5, 0)
	if err != nil || len(page.Results) != 1 {
		f.t.Fatalf("index search: %v %v", page.Results, err)
	}
	f.add.Index = index
	return page.Results[0].IndexRef
}

func (f *addFixture) request(user uuid.UUID, body any, status int) recordingAddResponse {
	f.t.Helper()
	return f.addSong(user, popOff, body, status)
}

func (f *addFixture) addSong(user uuid.UUID, mbid string, body any, status int) recordingAddResponse {
	f.t.Helper()
	w := f.send(user, "catalog/recordings/"+mbid+"/add", body)
	if w.Code != status {
		f.t.Fatalf("add = %d, want %d: %s", w.Code, status, w.Body)
	}
	var out recordingAddResponse
	if err := json.Unmarshal(w.Body.Bytes(), &out); err != nil {
		f.t.Fatal(err)
	}
	return out
}

func (f *addFixture) wait(user uuid.UUID, job string) int64 {
	f.t.Helper()
	got := f.outcome(user, job)
	if got.Status != download.StatusComplete || got.TrackID == nil {
		f.t.Fatalf("job = %+v", got)
	}
	return *got.TrackID
}

func (f *addFixture) status(user uuid.UUID, job string) GetJobResponse {
	f.t.Helper()
	var got GetJobResponse
	if err := json.Unmarshal(f.send(user, "downloads/"+job, nil).Body.Bytes(), &got); err != nil {
		f.t.Fatal(err)
	}
	return got
}

// outcome waits until the job has finished, either way.
func (f *addFixture) outcome(user uuid.UUID, job string) GetJobResponse {
	f.t.Helper()
	for deadline := time.Now().Add(60 * time.Second); time.Now().Before(deadline); time.Sleep(50 * time.Millisecond) {
		if got := f.status(user, job); got.Status == download.StatusComplete || got.Status == download.StatusFailed {
			return got
		}
	}
	f.t.Fatal("job did not finish")
	return GetJobResponse{}
}

func (f *addFixture) library(user uuid.UUID) []map[string]any {
	f.t.Helper()
	var page struct{ Tracks []map[string]any }
	if err := json.Unmarshal(f.send(user, libraryFields, nil).Body.Bytes(), &page); err != nil {
		f.t.Fatal(err)
	}
	return page.Tracks
}

func (f *addFixture) song(user uuid.UUID) map[string]any {
	f.t.Helper()
	rows := f.library(user)
	if len(rows) != 1 {
		f.t.Fatalf("library holds %d songs: %v", len(rows), rows)
	}
	return rows[0]
}

func (f *addFixture) audio(track int64) string {
	f.t.Helper()
	var key, source string
	if err := f.db.QueryRow(`SELECT storage_key, source_url FROM tracks WHERE id = $1`, track).Scan(&key, &source); err != nil {
		f.t.Fatal(err)
	}
	if len(f.store.data[key]) == 0 {
		f.t.Fatalf("track %d has no stored audio", track)
	}
	return source
}

func (f *addFixture) owned(user uuid.UUID) int64 {
	f.t.Helper()
	owned, err := f.repo.Owned(f.t.Context(), user, []string{popOff})
	if err != nil {
		f.t.Fatal(err)
	}
	return owned[popOff]
}

func wantFields(t *testing.T, got map[string]any, want map[string]any) {
	t.Helper()
	for key, value := range want {
		if fmt.Sprint(got[key]) != fmt.Sprint(value) {
			t.Errorf("%s = %v, want %v", key, got[key], value)
		}
	}
}

var savedPopOff = map[string]any{
	"title": "Pop Off Pop Off", "artist": "KiiiKiii", "album": "WhyKiiiKiii", "disc_number": 1, "track_number": 3,
	"recording_mbid": popOff, "release_group_mbid": whyKiiiKiii, "release_mbid": digitalIssue,
	"artwork_kind": "cover_art", "has_metadata_override": false,
}

func TestAddRecordingKeepsCatalogFacts(t *testing.T) {
	f := newAddFixture(t)
	chosen := f.upload("PickedByMe1", 147, nil) // six seconds too long, under another title
	f.mark("PickedByMe1.flaky")
	body := map[string]any{"url": "https://youtu.be/PickedByMe1", "editionMbid": digitalIssue}

	// Identical requests at once share one job.
	var group sync.WaitGroup
	jobs := make([]string, 6)
	for i := range jobs {
		group.Go(func() {
			w := f.send(f.account, "catalog/recordings/"+popOff+"/add", body)
			var out recordingAddResponse
			if err := json.Unmarshal(w.Body.Bytes(), &out); err != nil || w.Code != http.StatusCreated || out.Chosen != "listener" || len(out.Missing) != 0 {
				t.Errorf("add = %d %s", w.Code, w.Body)
			}
			jobs[i] = out.JobID
		})
	}
	group.Wait()
	for _, job := range jobs {
		if job == "" || job != jobs[0] {
			t.Fatalf("concurrent adds made different jobs: %v", jobs)
		}
	}

	// Lose Redis and restart. Then the first transfer fails and is retried.
	f.forgetRedis()
	f.restart()
	f.run()
	track := f.wait(f.account, jobs[0])
	if got := f.transfers(); len(got) != 1 {
		t.Fatalf("transfers = %v", got)
	}

	saved := f.song(f.account)
	wantFields(t, saved, savedPopOff)
	wantFields(t, saved, map[string]any{"cover_art_url": editionCover, "artwork_url": editionCover, "source_url": chosen, "mb_verified": false})
	provider := saved["metadata_provenance"].(map[string]any)["raw_provider"].(map[string]any)
	wantFields(t, provider, map[string]any{"title": "[4K] FANCAM 260815 random channel reupload", "artist": "Wrong Artist", "thumbnail": "https://i.ytimg.com/vi/PickedByMe1/wrong.jpg"})
	// Search reads the shared track, then shows this account its own song.
	for user, want := range map[uuid.UUID]string{f.account: "Pop Off Pop Off", f.other: "[4K] FANCAM 260815 random channel reupload"} {
		w := f.send(user, "search/recordings?q=fancam", nil)
		if !strings.Contains(w.Body.String(), `"title":"`+want+`"`) || strings.Contains(w.Body.String(), editionCover) != (user == f.account) {
			t.Errorf("search = %d %s", w.Code, w.Body)
		}
	}
	if again := f.request(f.account, body, http.StatusOK); again.TrackID != track || again.JobID != "" {
		t.Fatalf("repeat after saving = %+v", again)
	}

	// A later match, or a retry of the same job, cannot bring another name back.
	wrong, yes := uuid.New(), true
	if err := db.NewTrackRepository(f.db).UpdateMBMatch(t.Context(), track, &db.MBMatchUpdate{
		MBRecordingID: &wrong, MBReleaseID: &wrong, MBVerified: &yes, ApplyMBIdentity: true, Title: "Matched Title", Artist: "Matched Artist", Album: "Matched Album",
		CoverArtURL: "https://coverartarchive.org/release/" + wrong.String() + "/front-250",
	}); err != nil {
		t.Fatal(err)
	}
	wantFields(t, f.song(f.account), savedPopOff)
	wantFields(t, f.song(f.account), map[string]any{"cover_art_url": editionCover})
	if owned, err := f.repo.Owned(t.Context(), f.account, []string{popOff, wrong.String()}); err != nil || len(owned) != 1 || owned[popOff] != track {
		t.Fatalf("owned = %v %v, want only the song the listener named", owned, err)
	}

	// "Reset to original" returns to the song, not to the upload's title.
	edit := func(body string) map[string]any {
		t.Helper()
		w := f.put(f.account, fmt.Sprintf("tracks/%d/metadata-override", track), body)
		if w.Code != http.StatusOK {
			t.Fatalf("edit = %d %s", w.Code, w.Body)
		}
		var out map[string]any
		if err := json.Unmarshal(w.Body.Bytes(), &out); err != nil {
			t.Fatal(err)
		}
		return out
	}
	wantFields(t, edit(`{"title":"My Title","artist":null,"album":null}`), map[string]any{"has_metadata_override": true, "title": "My Title", "artist": nil})
	wantFields(t, f.song(f.account), map[string]any{"title": "My Title", "artist": "KiiiKiii", "album": "WhyKiiiKiii", "has_metadata_override": true, "track_number": 3})
	wantFields(t, edit(`{"title":null,"artist":"My Artist","album":null}`), map[string]any{"has_metadata_override": true, "title": nil, "artist": "My Artist"})
	wantFields(t, f.song(f.account), map[string]any{"title": "Pop Off Pop Off", "artist": "My Artist", "album": "WhyKiiiKiii"})
	wantFields(t, edit(`{"title":null,"artist":null,"album":null}`), map[string]any{"has_metadata_override": false, "title": nil})
	wantFields(t, f.song(f.account), savedPopOff)
}

// Requests that pass the first check together must still share one job.
func TestConcurrentAddsShareOneJob(t *testing.T) {
	f := newAddFixture(t)
	f.db.SetMaxIdleConns(12)
	for round := range 8 {
		mbid := uuid.NewString()
		start, jobs := make(chan struct{}), make([]string, 8)
		var ready, done sync.WaitGroup
		for i := range jobs {
			ready.Add(1)
			done.Go(func() {
				candidate, err := chosenUpload("https://www.youtube.com/watch?v=PickedByMe1")
				candidate.Recording = &download.Recording{MBID: mbid, Title: "Song", Chosen: download.ChosenListener}
				candidate.Title = "Song"
				ready.Done()
				<-start
				if err == nil {
					var state db.RecordingDownload
					if state, err = f.add.Downloads.CreateRecordingDownload(t.Context(), f.account, candidate, "test"); err == nil {
						jobs[i] = state.Download.Job.ID
					}
				}
				if err != nil {
					t.Error(err)
				}
			})
		}
		ready.Wait()
		close(start)
		done.Wait()
		var rows int
		if err := f.db.QueryRow(`SELECT count(*) FROM download_jobs WHERE recording->>'mbid' = $1`, mbid).Scan(&rows); err != nil || rows != 1 {
			t.Fatalf("round %d: %d jobs for one request (%v): %v", round, rows, err, jobs)
		}
	}
}

// radioIdentity is the recording radio takes an owned track to be.
func (f *addFixture) radioIdentity(user uuid.UUID, track int64) string {
	f.t.Helper()
	library := db.NewLibraryRepository(f.db)
	seed, _, err := db.NewTrackRepository(f.db).CreateTrackFromMetadata(f.t.Context(), "Seed Artist", "Seed", "", 60000, db.WithStorage("seed-key", 1))
	if err != nil {
		f.t.Fatal(err)
	}
	if _, err := library.AddTrackToLibrary(f.t.Context(), user, seed.ID); err != nil {
		f.t.Fatal(err)
	}
	defer f.delete(user, fmt.Sprintf("library/tracks/%d", seed.ID))
	request, err := radio.NewModeRequest([]int64{seed.ID}, nil, 5, radio.Mix)
	if err != nil {
		f.t.Fatal(err)
	}
	_, candidates, err := library.RadioCandidates(f.t.Context(), user, request)
	if err != nil {
		f.t.Fatal(err)
	}
	for _, candidate := range candidates {
		if candidate.ID == track {
			return candidate.RecordingMBID
		}
	}
	f.t.Fatalf("radio did not offer track %d", track)
	return ""
}

// A pick is the listener's own statement. It names nothing for anyone else.
func TestChosenSourceStaysWithItsAccount(t *testing.T) {
	f := newAddFixture(t)
	// The first is exactly as long as the song: length alone must not prove a pick.
	first, second, third := f.upload("PickedByA11", 141.3, map[string]any{"artist": nil, "uploader": nil}), f.upload("PickedByB11", 200, nil), f.upload("PickedByA22", 120, nil)
	f.run()
	pick := func(user uuid.UUID, link string) int64 {
		t.Helper()
		return f.wait(user, f.request(user, map[string]any{"url": link}, http.StatusCreated).JobID)
	}

	mine := pick(f.account, first)
	if f.owned(f.account) != mine || f.owned(f.other) != 0 {
		t.Fatalf("owned = %d and %d, want %d and none", f.owned(f.account), f.owned(f.other), mine)
	}

	// The other account saves the very same upload as a plain link.
	w := f.send(f.other, "downloads", map[string]any{"url": first})
	var plain CreateDownloadResponse
	if err := json.Unmarshal(w.Body.Bytes(), &plain); err != nil || w.Code != http.StatusCreated {
		t.Fatalf("plain download = %d %s", w.Code, w.Body)
	}
	if shared := f.wait(f.other, plain.JobID); shared != mine {
		t.Fatalf("one upload became two tracks: %d and %d", shared, mine)
	}
	theirs := f.song(f.other)
	wantFields(t, theirs, map[string]any{
		"title": "[4K] FANCAM 260815 random channel reupload", "artist": nil, "album": nil, "mb_verified": false, "has_metadata_override": false,
		"artwork_kind": "provider_thumbnail", "recording_mbid": nil, "mb_recording_id": nil, "track_number": nil,
	})
	wantFields(t, f.song(f.account), savedPopOff)

	// Ownership, membership, sources and radio take nothing from the pick.
	if f.owned(f.other) != 0 {
		t.Fatal("another account's pick counts as owned")
	}
	for _, user := range []uuid.UUID{f.account, f.other} {
		var resolution struct {
			Candidates []map[string]any `json:"candidates"`
		}
		if err := json.Unmarshal(f.send(user, "catalog/recordings/"+popOff+"/resolution", nil).Body.Bytes(), &resolution); err != nil || len(resolution.Candidates) != 0 {
			t.Fatalf("a pick became stored evidence: %v %v", resolution.Candidates, err)
		}
	}
	if w := f.send(f.other, "catalog/recordings/"+popOff+"/membership", map[string]any{"trackId": mine}); w.Code < 400 {
		t.Fatalf("membership accepted a pick as the recording: %d %s", w.Code, w.Body)
	}
	f.importRows(0, 1, catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: popOff, Title: "Pop Off Pop Off", Artist: "KiiiKiii", DurationMS: 141285}})
	// Search of a published catalog agrees with Owned for each account.
	searched := func(user uuid.UUID) int64 {
		t.Helper()
		page, err := f.repo.Search(t.Context(), user, catalog.Search{Kind: catalog.Song, Text: "Pop Off Pop Off", Limit: 5}, time.Now())
		if err != nil || len(page.Results) != 1 {
			t.Fatalf("catalog search = %+v %v", page.Results, err)
		}
		return page.Results[0].TrackID
	}
	if searched(f.account) != mine || searched(f.other) != 0 {
		t.Fatalf("catalog search shows tracks %d and %d, want %d and none", searched(f.account), searched(f.other), mine)
	}
	for _, user := range []uuid.UUID{f.account, f.other} {
		sources, err := f.repo.Sources(t.Context(), user, popOff, nil, nil)
		if err != nil || len(sources.Sources) != 0 || sources.Recording.TrackID != 0 {
			t.Fatalf("a pick became an authorized source: %+v %v", sources, err)
		}
		if got := f.radioIdentity(user, mine); got != "" {
			t.Fatalf("a pick gave radio the recording %s", got)
		}
	}

	// The other account adds the song from its own pick and hears that.
	if w := f.delete(f.other, fmt.Sprintf("library/tracks/%d", mine)); w.Code >= 400 {
		t.Fatalf("remove = %d %s", w.Code, w.Body)
	}
	copyB := pick(f.other, second)
	if copyB == mine || f.audio(mine) != first || f.audio(copyB) != second || f.owned(f.other) != copyB || f.owned(f.account) != mine {
		t.Fatalf("accounts share audio: %d %s, %d %s", mine, f.audio(mine), copyB, f.audio(copyB))
	}
	wantFields(t, f.song(f.other), savedPopOff)

	// Having the song, another source changes nothing until it is removed.
	if again := f.request(f.account, map[string]any{"url": third}, http.StatusOK); again.TrackID != mine {
		t.Fatalf("already saved = %+v, want track %d", again, mine)
	}
	if w := f.delete(f.account, fmt.Sprintf("library/tracks/%d", mine)); w.Code >= 400 {
		t.Fatalf("remove = %d %s", w.Code, w.Body)
	}
	if f.owned(f.account) != 0 {
		t.Fatal("a removed song still counts as owned")
	}
	replaced := pick(f.account, third)
	if replaced == mine || replaced == copyB || f.audio(replaced) != third || f.owned(f.account) != replaced {
		t.Fatalf("the new source was not used: track %d plays %s", replaced, f.audio(replaced))
	}
	wantFields(t, f.song(f.account), savedPopOff)
	if f.owned(f.other) != copyB || f.audio(copyB) != second || f.song(f.other)["source_url"] != second {
		t.Fatal("another account's copy changed")
	}
}

func TestAutomaticMatch(t *testing.T) {
	good := map[string]any{"title": "KiiiKiii - Pop Off Pop Off (Official Audio)", "artist": nil, "uploader": "KiiiKiii - Topic"}

	t.Run("a confirmed match verifies a new track", func(t *testing.T) {
		f := newAddFixture(t)
		link := f.upload("TopicUpload", 141.3, good)
		f.upload("FancamUploa", 141.3, nil)
		f.surface("youtube", "FancamUploa", "TopicUpload")
		f.run()
		job := f.request(f.account, map[string]any{}, http.StatusCreated)
		if job.Chosen != "automatic" {
			t.Fatalf("chosen = %q", job.Chosen)
		}
		track := f.wait(f.account, job.JobID)
		wantFields(t, f.song(f.account), savedPopOff)
		wantFields(t, f.song(f.account), map[string]any{"mb_verified": true, "mb_recording_id": popOff, "source_url": link, "cover_art_url": albumCover})
		// Another account that saves this upload gets the proven identity.
		if _, err := db.NewLibraryRepository(f.db).AddTrackToLibrary(t.Context(), f.other, track); err != nil {
			t.Fatal(err)
		}
		if f.owned(f.other) != track {
			t.Fatal("a verified copy is not owned")
		}
	})

	t.Run("an existing track keeps its name", func(t *testing.T) {
		f := newAddFixture(t)
		link := f.upload("TopicUpload", 141.3, good)
		f.surface("youtube", "TopicUpload")
		f.run()
		var plain CreateDownloadResponse
		if err := json.Unmarshal(f.send(f.other, "downloads", map[string]any{"url": link}).Body.Bytes(), &plain); err != nil {
			t.Fatal(err)
		}
		before := f.wait(f.other, plain.JobID)
		theirs := fmt.Sprint(f.song(f.other))
		if track := f.wait(f.account, f.request(f.account, map[string]any{}, http.StatusCreated).JobID); track != before {
			t.Fatalf("track = %d, want the shared %d", track, before)
		}
		wantFields(t, f.song(f.account), savedPopOff)
		if now := fmt.Sprint(f.song(f.other)); now != theirs {
			t.Fatalf("another account's song changed:\n%s\n%s", theirs, now)
		}
	})

	t.Run("audio of another length is not proof", func(t *testing.T) {
		f := newAddFixture(t)
		f.upload("TopicUpload", 120, good)
		listing, err := os.ReadFile(filepath.Join(f.dir, "TopicUpload.json"))
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(f.dir, "youtube.jsonl"), bytes.Replace(listing, []byte(`"duration":120`), []byte(`"duration":141`), 1), 0o600); err != nil {
			t.Fatal(err)
		}
		f.run()
		f.wait(f.account, f.request(f.account, map[string]any{}, http.StatusCreated).JobID)
		wantFields(t, f.song(f.account), savedPopOff)
		wantFields(t, f.song(f.account), map[string]any{"mb_verified": false, "mb_recording_id": nil})
	})

	t.Run("no match is not an outage", func(t *testing.T) {
		f := newAddFixture(t)
		f.upload("FancamUploa", 300, nil)
		f.surface("youtube", "FancamUploa")
		f.mark("soundcloud.down")
		f.refuse(map[string]any{}, http.StatusConflict, "NO_SOURCE_FOUND")
		f.mark("youtube.down")
		f.mark("music.down")
		f.refuse(map[string]any{}, http.StatusServiceUnavailable, "SOURCES_UNAVAILABLE")
	})
}

func (f *addFixture) refuse(body any, status int, code string) {
	f.t.Helper()
	w := f.send(f.account, "catalog/recordings/"+popOff+"/add", body)
	if w.Code != status || !strings.Contains(w.Body.String(), `"`+code+`"`) {
		f.t.Fatalf("add %v = %d %s, want %d %s", body, w.Code, w.Body, status, code)
	}
}

func TestAddRecordingWhileMusicBrainzIsBusy(t *testing.T) {
	f := newAddFixture(t)
	link := f.upload("PickedByMe1", 147, nil)
	// A release without the song is refused. One nobody can read is not.
	wrongRelease := uuid.NewString()
	f.refuse(map[string]any{"url": link, "editionMbid": wrongRelease}, http.StatusBadRequest, "EDITION_MISMATCH")
	f.busy.Store(true)
	f.refuse(map[string]any{"url": link}, http.StatusServiceUnavailable, "MUSIC_UNAVAILABLE")

	ref := f.index("Pop Off Pop Off")
	f.refuse(map[string]any{"url": link, "indexRef": "stale"}, http.StatusServiceUnavailable, "MUSIC_UNAVAILABLE")

	f.run()
	job := f.request(f.account, map[string]any{"url": link, "editionMbid": digitalIssue, "indexRef": ref}, http.StatusCreated)
	if fmt.Sprint(job.Missing) != "[edition trackPosition]" {
		t.Fatalf("missing = %v", job.Missing)
	}
	f.wait(f.account, job.JobID)
	wantFields(t, f.song(f.account), map[string]any{
		"title": "Pop Off Pop Off", "artist": "KiiiKiii", "album": "WhyKiiiKiii", "cover_art_url": albumCover,
		"release_group_mbid": whyKiiiKiii, "release_mbid": nil, "disc_number": nil, "track_number": nil,
	})
	// A repeat needs nobody else.
	f.request(f.account, map[string]any{"url": link}, http.StatusOK)

	w := f.send(f.account, "catalog/recordings/"+popOff+"/uploads?indexRef="+ref, nil)
	if w.Code != http.StatusOK || !strings.Contains(w.Body.String(), `"title":"Pop Off Pop Off"`) {
		t.Fatalf("uploads from the index = %d %s", w.Code, w.Body)
	}
}

// storeAlbum mounts a metadata file that has the album, with a second edition
// that lacks the song, and returns the song's reference in it.
func (f *addFixture) storeAlbum(other string) string {
	f.t.Helper()
	const act = `[{"name":"KiiiKiii","artist":{"id":"bdbc7927-6ff5-4a64-a2dd-9756323008e1","name":"KiiiKiii"}}]`
	path := filepath.Join(f.t.TempDir(), "index.sqlite")
	identity := func(kind, mbid, title string) catalog.Record {
		return catalog.Record{Identity: catalog.Identity{Kind: kind, MBID: mbid, Title: title, Artist: "KiiiKiii", ArtistMBIDs: []string{"bdbc7927-6ff5-4a64-a2dd-9756323008e1"}}, Credits: []string{"KiiiKiii"}}
	}
	song := identity(catalog.Song, popOff, "Pop Off Pop Off")
	song.Album, song.AlbumMBID, song.DurationMS = "WhyKiiiKiii", whyKiiiKiii, 141285
	tracks := ""
	for i, recording := range []string{uuid.NewString(), uuid.NewString(), popOff} {
		tracks += fmt.Sprintf(`,{"position":%d,"number":"%d","title":"%s","length":141285,"recording":{"id":"%s"}}`, i+1, i+1, []string{"A", "B", "Pop Off Pop Off"}[i], recording)
	}
	media := `"media":[{"position":1,"format":"Digital Media","track-count":`
	lists := catalogtest.Tracklists(1,
		`{"group":{"id":"`+whyKiiiKiii+`","title":"WhyKiiiKiii","primary-type":"EP","artist-credit":`+act+`,"releases":[{"id":"`+digitalIssue+`","title":"WhyKiiiKiii","date":"2026-08-10","country":"XW","status":"Official",`+media+`3}]},`+
			`{"id":"`+other+`","title":"WhyKiiiKiii","date":"2026-08-11","status":"Official",`+media+`1}]}]}}`,
		`{"release":{"id":"`+digitalIssue+`","release-group":"`+whyKiiiKiii+`","media":[{"tracks":[`+tracks[1:]+`]}]}}`,
		`{"release":{"id":"`+other+`","release-group":"`+whyKiiiKiii+`","media":[{"tracks":[{"position":1,"number":"1","title":"C","recording":{"id":"`+uuid.NewString()+`"}}]}]}}`)
	if _, err := metadataindex.BuildWithTracklists(f.t.Context(), path, bytes.NewReader(catalogtest.Feed(0, 1, song, identity(catalog.Album, whyKiiiKiii, "WhyKiiiKiii"))), bytes.NewReader(lists)); err != nil {
		f.t.Fatal(err)
	}
	index, err := metadataindex.Open(f.t.Context(), path)
	if err != nil {
		f.t.Fatal(err)
	}
	f.t.Cleanup(func() { _ = index.Close() })
	f.add.Index = index
	page, err := index.SourceSearch(f.t.Context(), catalog.Song, "Pop Off Pop Off", 5, 0)
	if err != nil || len(page.Results) != 1 {
		f.t.Fatal(page, err)
	}
	return page.Results[0].IndexRef
}

// The file has the album, so a song keeps its place on it through an outage.
func TestAddRecordingFromTheStoredAlbum(t *testing.T) {
	other := uuid.NewString()
	for _, from := range []string{"album page", "search"} {
		t.Run(from, func(t *testing.T) {
			f := newAddFixture(t)
			link := f.upload("PickedByMe1", 147, nil)
			f.busy.Store(true)
			ref := f.storeAlbum(other)
			body := map[string]any{"url": link, "editionMbid": digitalIssue}
			if from == "search" {
				body = map[string]any{"url": link, "indexRef": ref}
			}
			f.refuse(map[string]any{"url": link, "editionMbid": other}, http.StatusBadRequest, "EDITION_MISMATCH")
			f.run()
			job := f.request(f.account, body, http.StatusCreated)
			if len(job.Missing) != 0 {
				t.Fatalf("missing = %v", job.Missing)
			}
			f.wait(f.account, job.JobID)
			wantFields(t, f.song(f.account), savedPopOff)
		})
	}
}

// MusicBrainz gave the song a new ID after the file was made. The album page
// still shows the old one, so it must still work.
func TestAddRecordingUnderAnIDMergedSince(t *testing.T) {
	f := newAddFixture(t)
	link := f.upload("PickedByMe1", 147, nil)
	f.storeAlbum(uuid.NewString())
	f.add.Music = musicbrainz.NewClientWithTransport(nil, addTransport(func(r *http.Request) (*http.Response, error) {
		body, err := os.ReadFile("../musicbrainz/testdata/release-whykiiikiii.json")
		if err != nil || !strings.HasSuffix(r.URL.Path, digitalIssue) {
			return &http.Response{StatusCode: http.StatusNotFound, Header: http.Header{}, Body: io.NopCloser(strings.NewReader("{}")), Request: r}, err
		}
		body = bytes.ReplaceAll(body, []byte(popOff), []byte("11111111-2222-4333-8444-555555555555"))
		return &http.Response{StatusCode: http.StatusOK, Header: http.Header{}, Body: io.NopCloser(bytes.NewReader(body)), Request: r}, nil
	}))
	f.refuse(map[string]any{"url": link, "editionMbid": uuid.NewString()}, http.StatusBadRequest, "EDITION_MISMATCH")
	f.run()
	f.wait(f.account, f.request(f.account, map[string]any{"url": link, "editionMbid": digitalIssue}, http.StatusCreated).JobID)
	wantFields(t, f.song(f.account), savedPopOff)
}

// An album page has no row of the file to name, but it knows its edition.
func TestUploadsFromTheStoredAlbumWhileMusicBrainzIsBusy(t *testing.T) {
	f := newAddFixture(t)
	f.storeAlbum(uuid.NewString())
	f.busy.Store(true)
	path := "catalog/recordings/" + popOff + "/uploads"
	if w := f.send(f.account, path+"?editionMbid="+digitalIssue, nil); w.Code != http.StatusOK ||
		!strings.Contains(w.Body.String(), `"title":"Pop Off Pop Off","artist":"KiiiKiii","durationMs":141285`) {
		t.Fatalf("uploads = %d %s", w.Code, w.Body)
	}
	for query, status := range map[string]int{"?editionMbid=nonsense": http.StatusBadRequest, "": http.StatusServiceUnavailable, "?editionMbid=" + uuid.NewString(): http.StatusServiceUnavailable} {
		if w := f.send(f.account, path+query, nil); w.Code != status {
			t.Fatalf("uploads%s = %d %s, want %d", query, w.Code, w.Body, status)
		}
	}
}

type hangUp struct {
	recordingUploadFinder
	now func()
}

func (h hangUp) SearchUploads(ctx context.Context, facts discovery.RecordingFacts, query, provider string, settled discovery.SettledFacts) discovery.RecordingUploads {
	h.now()
	return h.recordingUploadFinder.SearchUploads(ctx, facts, query, provider, settled)
}

// Closing the app right after tapping Add must not lose the song.
func TestAddOutlivesItsRequest(t *testing.T) {
	f := newAddFixture(t)
	f.upload("TopicUpload", 141.3, map[string]any{"title": "KiiiKiii - Pop Off Pop Off (Official Audio)", "artist": nil, "uploader": "KiiiKiii - Topic"})
	f.surface("youtube", "TopicUpload")
	ctx, cancel := context.WithCancel(t.Context())
	f.add.Uploads = hangUp{f.add.Uploads, cancel}
	f.router.ServeHTTP(httptest.NewRecorder(), f.signed(http.MethodPost, f.account, "catalog/recordings/"+popOff+"/add", map[string]any{}).WithContext(ctx))
	if ctx.Err() == nil || f.jobs() != 1 {
		t.Fatalf("hung up = %v, jobs = %d", ctx.Err(), f.jobs())
	}
	f.run()
	// Opening the app again and tapping Add joins the same download.
	again := f.request(f.account, map[string]any{}, http.StatusCreated)
	f.wait(f.account, again.JobID)
	wantFields(t, f.song(f.account), savedPopOff)
	if f.jobs() != 1 {
		t.Fatalf("jobs = %d", f.jobs())
	}
}

func TestRecordingUploads(t *testing.T) {
	f := newAddFixture(t)
	f.upload("TopicUpload", 141.3, map[string]any{"title": "Pop Off Pop Off", "artist": "KiiiKiii", "uploader": "KiiiKiii - Topic", "thumbnail": "https://i.ytimg.com/vi/TopicUpload/hq.jpg"})
	f.upload("PracticeVid", 147, map[string]any{"title": "KiiiKiii 'Pop Off Pop Off' Dance Practice", "artist": nil, "uploader": "KiiiKiii"})
	f.upload("FancamUploa", 300, nil)
	f.surface("youtube", "FancamUploa", "PracticeVid", "TopicUpload")
	f.mark("soundcloud.down")

	get := func(query string, status int) recordingUploadsResponse {
		t.Helper()
		w := f.send(f.account, "catalog/recordings/"+popOff+"/uploads"+query, nil)
		if w.Code != status {
			t.Fatalf("uploads%s = %d, want %d: %s", query, w.Code, status, w.Body)
		}
		var out recordingUploadsResponse
		if err := json.Unmarshal(w.Body.Bytes(), &out); err != nil {
			t.Fatal(err)
		}
		return out
	}
	got := get("?q=&provider=&indexRef=", http.StatusOK)
	if got.Query != "KiiiKiii Pop Off Pop Off" || got.Recording != (recordingFactsResponse{MBID: popOff, Title: "Pop Off Pop Off", Artist: "KiiiKiii", DurationMs: 141285}) {
		t.Fatalf("recording = %+v, query = %q", got.Recording, got.Query)
	}
	// One failed provider does not hide the other, and a poor match stays.
	if fmt.Sprint(got.Providers) != "[{youtube ok} {soundcloud failed}]" || len(got.Uploads) != 3 {
		t.Fatalf("providers = %v, uploads = %+v", got.Providers, got.Uploads)
	}
	best, practice, fancam := got.Uploads[0], got.Uploads[1], got.Uploads[2]
	if best.Fit != "likely" || !best.Automatic || best.Differs || best.URL != "https://www.youtube.com/watch?v=TopicUpload" || best.PreviewURL != best.URL || best.ThumbnailURL == "" || *best.LengthDeltaMs != 15 {
		t.Errorf("best = %+v", best)
	}
	if practice.Fit != "possible" || practice.Automatic || practice.VersionWord != "dance practice" || !practice.Differs || *practice.LengthDeltaMs != 5715 {
		t.Errorf("practice = %+v", practice)
	}
	if fancam.Fit != "other" || !fancam.Differs || fancam.Title != "[4K] FANCAM 260815 random channel reupload" {
		t.Errorf("fancam = %+v", fancam)
	}

	link := get("?q="+url.QueryEscape("https://youtu.be/FancamUploa?si=shared"), http.StatusOK)
	if len(link.Uploads) != 1 || link.Uploads[0].URL != "https://www.youtube.com/watch?v=FancamUploa" || fmt.Sprint(link.Providers) != "[{youtube ok}]" {
		t.Fatalf("link = %+v", link)
	}
	if words := get("?provider=youtube&q="+url.QueryEscape("another wording"), http.StatusOK); words.Uploads[0].Automatic || words.Uploads[0].Fit != "likely" {
		t.Errorf("another search claimed the automatic pick: %+v", words.Uploads[0])
	}
	f.mark("youtube.down")
	f.mark("music.down")
	get("?q=private+words", http.StatusOK)
	if logs := f.logs.String(); !strings.Contains(logs, "/uploads") || strings.Contains(logs, "private") || strings.Contains(logs, "another wording") {
		t.Errorf("the listener's words were logged, or nothing was: %.600s", logs)
	}
	if down := get("", http.StatusOK); fmt.Sprint(down.Providers) != "[{youtube failed} {soundcloud failed}]" || down.Uploads == nil || len(down.Uploads) != 0 {
		t.Fatalf("outage = %+v", down)
	}
	for query, code := range map[string]string{
		"?q=" + url.QueryEscape("https://example.com/song.mp3"): "UNSUPPORTED_LINK",
		"?provider=spotify": "INVALID_REQUEST",
		"?artist=someone":   "INVALID_REQUEST",
		"?q=one&q=two":      "INVALID_REQUEST",
	} {
		if w := f.send(f.account, "catalog/recordings/"+popOff+"/uploads"+query, nil); w.Code != http.StatusBadRequest || !strings.Contains(w.Body.String(), `"`+code+`"`) {
			t.Errorf("uploads%s = %d %s", query, w.Code, w.Body)
		}
	}
}

func TestAddRecordingRefusesWhatDownloadsRefuses(t *testing.T) {
	f := newAddFixture(t)
	for _, link := range []string{"", "http://www.youtube.com/watch?v=PickedByMe1", "https://example.com/a.mp3", "file:///etc/passwd", "https://user:pw@youtube.com/watch?v=PickedByMe1"} {
		f.refuse(map[string]any{"url": link}, http.StatusBadRequest, "INVALID_URL")
		if w := f.send(f.account, "downloads", map[string]any{"url": link}); w.Code != http.StatusBadRequest {
			t.Errorf("/downloads takes %q: %d", link, w.Code)
		}
	}
	f.refuse(map[string]any{"title": "a client never sends metadata"}, http.StatusBadRequest, "INVALID_REQUEST")
	if w := f.send(f.account, "catalog/recordings/not-an-id/add", map[string]any{}); w.Code != http.StatusBadRequest {
		t.Errorf("bad ID = %d", w.Code)
	}
	if got := f.transfers(); len(got) != 0 {
		t.Errorf("a refused request downloaded %v", got)
	}
}
