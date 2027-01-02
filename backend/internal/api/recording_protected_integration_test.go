package api

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/openmusicplayer/backend/internal/discovery"
	"github.com/openmusicplayer/backend/internal/download"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
)

// listed is one line per upload: its address, fit and the server's own pick.
func listed(found recordingUploadsResponse) string {
	var lines []string
	for _, upload := range found.Uploads {
		line := upload.URL[strings.LastIndexAny(upload.URL, "=/")+1:] + " " + string(upload.Fit)
		if upload.Automatic {
			line += " automatic"
		}
		lines = append(lines, line)
	}
	return strings.Join(lines, ", ")
}

func TestProtectedUploadsAreLeftOut(t *testing.T) {
	f := newAddFixture(t)
	video := f.upload("TopicUpload", 141.3, map[string]any{"title": "Pop Off Pop Off", "artist": "KiiiKiii", "uploader": "KiiiKiii - Topic"})
	f.soundcloud("official", "Pop Off Pop Off", "KiiiKiii")
	f.mark("official.protected")
	repost := f.soundcloud("repost", "KiiiKiii - Pop Off Pop Off", "someone")
	f.soundcloud("stuck", "Pop Off Pop Off", "KiiiKiii")
	f.mark("stuck.stuck")
	picked := func(want string) {
		t.Helper()
		job := f.request(f.account, map[string]any{}, http.StatusCreated)
		var source string
		if err := f.db.QueryRow(`SELECT url FROM download_jobs WHERE id = $1`, job.JobID).Scan(&source); err != nil || source != want || job.Chosen != "automatic" {
			t.Fatalf("add picked %q (%v), want %q", source, err, want)
		}
		if _, err := f.db.Exec(`UPDATE download_jobs SET status = 'failed' WHERE id = $1`, job.JobID); err != nil {
			t.Fatal(err)
		}
	}

	// The protected upload would rank beside the good one.
	f.surface("youtube", "TopicUpload")
	f.surface("soundcloud", "official", "repost")
	if got := listed(f.uploads("")); got != "TopicUpload likely automatic, repost likely" {
		t.Errorf("uploads = %s", got)
	}
	picked(video)

	// YouTube is down: the next upload that can be downloaded is used.
	f.mark("youtube.down")
	f.mark("music.down")
	if got := listed(f.uploads("")); got != "repost likely automatic" {
		t.Errorf("uploads without YouTube = %s", got)
	}
	picked(repost)

	// Only a protected match is no match.
	before := f.jobs()
	f.surface("soundcloud", "official")
	if got := f.uploads(""); len(got.Uploads) != 0 || fmt.Sprint(got.Providers) != "[{youtube failed} {soundcloud ok}]" {
		t.Errorf("only a protected match = %+v", got)
	}
	f.refuse(map[string]any{}, http.StatusConflict, "NO_SOURCE_FOUND")

	// A check that does not finish leaves the row for the listener to try.
	f.surface("soundcloud", "stuck")
	started := time.Now()
	if got := listed(f.uploads("")); got != "stuck likely" || time.Since(started) > recordingSourceBudget {
		t.Errorf("an unfinished check = %s after %s", got, time.Since(started))
	}
	f.refuse(map[string]any{}, http.StatusConflict, "NO_SOURCE_FOUND")

	// A pasted link, in either route.
	const link = "https://soundcloud.com/label/official"
	if w := f.send(f.account, "catalog/recordings/"+popOff+"/uploads?q="+url.QueryEscape(link), nil); w.Code != http.StatusBadRequest || !strings.Contains(w.Body.String(), `"PROTECTED_LINK"`) {
		t.Errorf("pasted link = %d %s", w.Code, w.Body)
	}
	f.refuse(map[string]any{"url": link}, http.StatusBadRequest, "PROTECTED_LINK")
	if after := f.jobs(); after != before {
		t.Errorf("refused requests made %d jobs", after-before)
	}
}

// The older route takes any link, so the job itself must stop at the first try.
func TestProtectedDownloadFailsOnce(t *testing.T) {
	f := newAddFixture(t)
	link := f.soundcloud("official", "Pop Off Pop Off", "KiiiKiii")
	f.mark("official.protected")
	f.run()
	var job CreateDownloadResponse
	if w := f.send(f.account, "downloads", map[string]any{"url": link}); json.Unmarshal(w.Body.Bytes(), &job) != nil || w.Code != http.StatusCreated {
		t.Fatalf("download = %d %s", w.Code, w.Body)
	}
	var got GetJobResponse
	for deadline := time.Now().Add(20 * time.Second); got.Status != download.StatusFailed && time.Now().Before(deadline); time.Sleep(50 * time.Millisecond) {
		if err := json.Unmarshal(f.send(f.account, "downloads/"+job.JobID, nil).Body.Bytes(), &got); err != nil {
			t.Fatal(err)
		}
	}
	time.Sleep(1500 * time.Millisecond) // a retry would start after one second
	if attempts := f.recorded("attempts"); got.Status != download.StatusFailed || !strings.Contains(got.Error, "protected") || len(attempts) != 1 {
		t.Fatalf("job = %+v after %d attempts", got, len(attempts))
	}
}

// "Sign in to confirm you're not a bot" is an outage of that provider. What the
// search still returned stays listed.
func TestABotRefusalIsAnOutage(t *testing.T) {
	f := newAddFixture(t)
	f.upload("SongFromYTM", 141.3, map[string]any{"title": "Pop Off Pop Off", "artist": nil, "uploader": nil, "duration": nil})
	f.surface("music", "SongFromYTM")
	f.mark("SongFromYTM.bot") // the search answers, its detail read is refused
	f.mark("soundcloud.down")
	if got := f.uploads(""); fmt.Sprint(got.Providers) != "[{youtube failed} {soundcloud failed}]" || listed(got) != "SongFromYTM possible" {
		t.Errorf("refused detail read = %+v", got)
	}
	f.refuse(map[string]any{}, http.StatusServiceUnavailable, "SOURCES_UNAVAILABLE")

	f.mark("youtube.bot")
	f.mark("music.bot")
	if got := f.uploads(""); fmt.Sprint(got.Providers) != "[{youtube failed} {soundcloud failed}]" || len(got.Uploads) != 0 {
		t.Errorf("refused search = %+v", got)
	}
	f.refuse(map[string]any{}, http.StatusServiceUnavailable, "SOURCES_UNAVAILABLE")
	if got := f.uploads("?q=" + url.QueryEscape("https://youtu.be/SongFromYTM")); fmt.Sprint(got.Providers) != "[{youtube failed}]" || len(got.Uploads) != 0 {
		t.Errorf("refused link = %+v", got)
	}
}

// The index already names the song, so a silent MusicBrainz delays nothing. Its
// answer is still used when it is there by the end.
func TestUploadsDoNotWaitForMusicBrainz(t *testing.T) {
	f := newAddFixture(t)
	f.upload("TopicUpload", 141.3, map[string]any{"title": "Pop Off Pop Off", "artist": "KiiiKiii", "uploader": "KiiiKiii - Topic"})
	f.surface("youtube", "TopicUpload")
	ref := f.index("POP OFF POP OFF") // tells an indexed title from MusicBrainz's
	// The search ends after MusicBrainz has answered.
	f.mark("youtube.held")
	f.add.Music = musicbrainz.NewClientWithTransport(nil, addTransport(func(r *http.Request) (*http.Response, error) {
		defer os.Remove(filepath.Join(f.dir, "youtube.held"))
		body, err := os.ReadFile(filepath.Join("..", "musicbrainz", "testdata", "recording-pop-off-pop-off.json"))
		return &http.Response{StatusCode: http.StatusOK, Header: http.Header{}, Body: io.NopCloser(bytes.NewReader(body)), Request: r}, err
	}))
	if got := f.uploads("?indexRef=" + ref); got.Recording.Title != "Pop Off Pop Off" || listed(got) != "TopicUpload likely automatic" {
		t.Errorf("with MusicBrainz = %+v", got)
	}
	f.add.Music = musicbrainz.NewClientWithTransport(nil, addTransport(func(r *http.Request) (*http.Response, error) {
		<-r.Context().Done()
		return &http.Response{Body: io.NopCloser(strings.NewReader(""))}, r.Context().Err()
	}))
	started := time.Now()
	got := f.uploads("?indexRef=" + ref)
	if took := time.Since(started); got.Recording.Title != "POP OFF POP OFF" || listed(got) != "TopicUpload likely automatic" || took >= recordingIdentityBudget {
		t.Errorf("without MusicBrainz = %+v after %s", got, took)
	}
	if f.add.Uploads.UploadAccess(t.Context(), "https://www.youtube.com/watch?v=TopicUpload") != discovery.AccessOpen {
		t.Error("YouTube uploads are not read")
	}
}
