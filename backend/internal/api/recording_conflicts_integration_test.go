package api

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/download"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
	"github.com/openmusicplayer/backend/internal/storage"
)

// Another song on the fixture release.
const heyHi = "6b40f472-325f-4f6b-ae5a-43e010866c21"

func (f *addFixture) remove(track int64) {
	f.t.Helper()
	if w := f.delete(f.account, fmt.Sprintf("library/tracks/%d", track)); w.Code >= 400 {
		f.t.Fatalf("remove = %d %s", w.Code, w.Body)
	}
}

func TestOneUploadIsOneSong(t *testing.T) {
	t.Run("refused", func(t *testing.T) {
		f := newAddFixture(t)
		link := f.upload("FullAlbum01", 147, nil)
		body := map[string]any{"url": link, "editionMbid": digitalIssue}
		f.run()
		first := f.wait(f.account, f.request(f.account, body, http.StatusCreated).JobID)
		jobs := f.jobs()
		w := f.send(f.account, "catalog/recordings/"+heyHi+"/add", body)
		var refusal struct {
			Code   string
			UsedBy struct{ RecordingMBID, Title string }
		}
		if err := json.Unmarshal(w.Body.Bytes(), &refusal); err != nil || w.Code != http.StatusConflict || refusal.Code != "UPLOAD_ALREADY_USED" ||
			refusal.UsedBy.RecordingMBID != popOff || refusal.UsedBy.Title != "Pop Off Pop Off" || f.jobs() != jobs {
			t.Fatalf("second song = %d %s, %d new jobs", w.Code, w.Body, f.jobs()-jobs)
		}
		wantFields(t, f.song(f.account), savedPopOff)
		// It is this account's rule. Another one may call the upload what it wants.
		f.wait(f.other, f.addSong(f.other, heyHi, body, http.StatusCreated).JobID)
		wantFields(t, f.song(f.other), map[string]any{"recording_mbid": heyHi})

		f.remove(first)
		f.wait(f.account, f.addSong(f.account, heyHi, body, http.StatusCreated).JobID)
		wantFields(t, f.song(f.account), map[string]any{"recording_mbid": heyHi, "release_mbid": digitalIssue})
	})
	t.Run("raced", func(t *testing.T) {
		f := newAddFixture(t)
		body := map[string]any{"url": f.upload("FullAlbum01", 147, nil), "editionMbid": digitalIssue}
		first, second := f.request(f.account, body, http.StatusCreated), f.addSong(f.account, heyHi, body, http.StatusCreated)
		f.run()
		f.wait(f.account, first.JobID)
		if got := f.outcome(f.account, second.JobID); got.Status != download.StatusFailed || !strings.Contains(got.Error, `already saved as "Pop Off Pop Off"`) {
			t.Fatalf("second job = %+v", got)
		}
		time.Sleep(1500 * time.Millisecond) // a retry would start after one second
		if attempts := f.recorded("attempts"); len(attempts) != 2 {
			t.Errorf("attempts = %v", attempts)
		}
		wantFields(t, f.song(f.account), savedPopOff)
	})
}

func TestNewestPickWins(t *testing.T) {
	good := map[string]any{"title": "KiiiKiii - Pop Off Pop Off (Official Audio)", "artist": nil, "uploader": "KiiiKiii - Topic"}
	// settle checks that only the winner was saved, and that the loser says it ended.
	settle := func(t *testing.T, f *addFixture, old, latest recordingAddResponse, link string) {
		t.Helper()
		track := f.wait(f.account, latest.JobID)
		if got := f.outcome(f.account, old.JobID); got.Status != download.StatusFailed || !strings.Contains(got.Error, "newer choice") {
			t.Errorf("replaced job = %+v", got)
		}
		var status string
		if err := f.db.QueryRow(`SELECT status FROM download_jobs WHERE id = $1`, old.JobID).Scan(&status); err != nil || status != download.StatusFailed {
			t.Errorf("replaced row = %s %v", status, err)
		}
		if list := f.send(f.account, "downloads", nil).Body.String(); strings.Contains(list, old.JobID) || !strings.Contains(list, latest.JobID) {
			t.Errorf("imports = %s; want the latest pick and not the replaced one", list)
		}
		if f.owned(f.account) != track || f.audio(track) != link {
			t.Errorf("trackId %d plays %s, want %d playing %s", f.owned(f.account), f.audio(f.owned(f.account)), track, link)
		}
		wantFields(t, f.song(f.account), savedPopOff)
		wantFields(t, f.song(f.account), map[string]any{"source_url": link})
	}
	t.Run("over an automatic add", func(t *testing.T) {
		f := newAddFixture(t)
		f.upload("TopicUpload", 141.3, good)
		f.surface("youtube", "TopicUpload")
		link := f.upload("PickedByMe1", 147, nil)
		old := f.request(f.account, map[string]any{}, http.StatusCreated)
		latest := f.request(f.account, map[string]any{"url": link}, http.StatusCreated)
		if got := f.status(f.account, old.JobID); got.Status != download.StatusFailed {
			t.Errorf("replaced job reads %q before any worker ran", got.Status)
		}
		// An automatic add never replaces a pick.
		if again := f.request(f.account, map[string]any{}, http.StatusCreated); again.JobID != latest.JobID || again.Chosen != "listener" {
			t.Errorf("automatic add after a pick = %+v", again)
		}
		f.run()
		settle(t, f, old, latest, link)
	})
	t.Run("over an older pick, after a restart", func(t *testing.T) {
		f := newAddFixture(t)
		wrong, right := f.upload("WrongPick01", 120, nil), f.upload("RightPick01", 141.3, nil)
		old := f.request(f.account, map[string]any{"url": wrong}, http.StatusCreated)
		latest := f.request(f.account, map[string]any{"url": right}, http.StatusCreated)
		f.restart()
		f.run()
		settle(t, f, old, latest, right)
	})
	t.Run("while the older one downloads", func(t *testing.T) {
		f := newAddFixture(t)
		wrong, right := f.upload("WrongPick01", 120, nil), f.upload("RightPick01", 141.3, nil)
		f.mark("WrongPick01.held")
		f.run()
		old := f.request(f.account, map[string]any{"url": wrong}, http.StatusCreated)
		for deadline := time.Now().Add(10 * time.Second); len(f.recorded("attempts")) == 0 && time.Now().Before(deadline); {
			time.Sleep(20 * time.Millisecond)
		}
		latest := f.request(f.account, map[string]any{"url": right}, http.StatusCreated)
		if err := os.Remove(filepath.Join(f.dir, "WrongPick01.held")); err != nil {
			t.Fatal(err)
		}
		settle(t, f, old, latest, right)
	})
}

// A listener fixes a bad recording by choosing another upload for the song.
func TestAPickReplacesTheSavedCopy(t *testing.T) {
	type place struct {
		added    time.Time
		liked    bool
		playlist string
	}
	where := func(f *addFixture, user uuid.UUID, track int64) (p place) {
		t.Helper()
		if err := f.db.QueryRow(`SELECT l.added_at, EXISTS (SELECT 1 FROM track_favorites WHERE user_id = $1 AND track_id = $2),
			(SELECT string_agg(p.name || p.position, ' ' ORDER BY p.name) FROM (SELECT l.name, t.position, t.track_id FROM playlists l
				JOIN playlist_tracks t ON t.playlist_id = l.id WHERE l.user_id = $1) p WHERE p.track_id = $2)
			FROM user_library l WHERE l.user_id = $1 AND l.track_id = $2`, user, track).Scan(&p.added, &p.liked, &p.playlist); err != nil {
			t.Fatal(err)
		}
		return p
	}
	start := func(t *testing.T) (f *addFixture, wrong, right string, track int64) {
		f = newAddFixture(t)
		wrong, right = f.upload("WrongPick01", 120, nil), f.upload("RightPick01", 141.3, nil)
		f.run()
		return f, wrong, right, f.wait(f.account, f.request(f.account, map[string]any{"url": wrong}, http.StatusCreated).JobID)
	}
	hold := func(f *addFixture, link string) recordingAddResponse {
		t.Helper()
		f.mark("RightPick01.held")
		job := f.request(f.account, map[string]any{"url": link}, http.StatusCreated)
		for deadline := time.Now().Add(10 * time.Second); len(f.recorded("attempts")) < 2 && time.Now().Before(deadline); {
			time.Sleep(20 * time.Millisecond)
		}
		return job
	}
	release := func(f *addFixture) {
		t.Helper()
		if err := os.Remove(filepath.Join(f.dir, "RightPick01.held")); err != nil {
			t.Fatal(err)
		}
	}

	t.Run("in its place, once it is here", func(t *testing.T) {
		f, wrong, right, old := start(t)
		f.wait(f.other, f.request(f.other, map[string]any{"url": wrong}, http.StatusCreated).JobID)
		for _, user := range []uuid.UUID{f.account, f.other} {
			f.mustExec(`UPDATE user_library SET added_at = '2026-01-02T03:04:05Z' WHERE user_id = $1`, user)
			f.mustExec(`INSERT INTO track_favorites(user_id, track_id) VALUES ($1, $2)`, user, old)
			f.mustExec(`WITH p AS (INSERT INTO playlists(user_id, name) VALUES ($1, 'mine') RETURNING id)
				INSERT INTO playlist_tracks(playlist_id, track_id, position) SELECT id, $2, 7 FROM p`, user, old)
		}
		// This one mirrors a playlist elsewhere.
		f.mustExec(`WITH p AS (INSERT INTO playlists(user_id, name) VALUES ($1, 'followed') RETURNING id),
			t AS (INSERT INTO playlist_tracks(playlist_id, track_id, position) SELECT id, $2, 0 FROM p),
			b AS (INSERT INTO playlist_source_bindings(playlist_id, user_id, provider, provider_playlist_id, canonical_url) SELECT id, $1, 'youtube', 'list', 'https://example.test/list' FROM p RETURNING id)
			INSERT INTO playlist_source_entries(source_binding_id, provider_entry_id, track_id, source_order) SELECT id, 'entry', $2, 0 FROM b`, f.account, old)
		if w := f.put(f.account, fmt.Sprintf("tracks/%d/metadata-override", old), `{"title":"My Title","artist":null,"album":null}`); w.Code != http.StatusOK {
			t.Fatalf("edit = %d %s", w.Code, w.Body)
		}
		before, others := where(f, f.account, old), where(f, f.other, old)
		if before.playlist != "followed0 mine7" {
			t.Fatalf("playlists = %q", before.playlist)
		}

		job := hold(f, right)
		if f.owned(f.account) != old || f.audio(old) != wrong {
			t.Error("the old copy is gone before the new one is here")
		}
		release(f)
		track := f.wait(f.account, job.JobID)
		if track == old || f.owned(f.account) != track || f.audio(track) != right {
			t.Fatalf("track %d plays %s; was %d", track, f.audio(track), old)
		}
		wantFields(t, f.song(f.account), map[string]any{"title": "My Title", "artist": "KiiiKiii", "source_url": right, "recording_mbid": popOff, "track_number": 3})
		if after := where(f, f.account, track); after != before || !after.liked {
			t.Errorf("place = %+v, was %+v", after, before)
		}
		f.count(`playlist_source_entries WHERE track_id = $1`, 1, track)
		if now := where(f, f.other, old); now != others || f.owned(f.other) != old {
			t.Errorf("another account's copy changed: %+v, was %+v", now, others)
		}
		for _, body := range []map[string]any{{}, {"url": right}} {
			if again := f.request(f.account, body, http.StatusOK); again.TrackID != track {
				t.Errorf("add %v = %+v, want track %d", body, again, track)
			}
		}
	})
	t.Run("not if it fails", func(t *testing.T) {
		f, wrong, _, old := start(t)
		job := f.request(f.account, map[string]any{"url": "https://www.youtube.com/watch?v=MissingPic1"}, http.StatusCreated)
		if got := f.outcome(f.account, job.JobID); got.Status != download.StatusFailed {
			t.Fatalf("job = %+v", got)
		}
		if f.owned(f.account) != old || f.audio(old) != wrong {
			t.Error("the old copy is gone")
		}
		wantFields(t, f.song(f.account), savedPopOff)
	})
	t.Run("not if they pick the old one again", func(t *testing.T) {
		f, wrong, right, old := start(t)
		job := hold(f, right)
		if back := f.request(f.account, map[string]any{"url": wrong}, http.StatusOK); back.TrackID != old {
			t.Errorf("the saved pick = %+v, want track %d", back, old)
		}
		release(f)
		if got := f.outcome(f.account, job.JobID); got.Status != download.StatusFailed || !strings.Contains(got.Error, "newer choice") {
			t.Errorf("the pick they took back = %+v", got)
		}
		if f.owned(f.account) != old {
			t.Errorf("trackId %d, want %d", f.owned(f.account), old)
		}
	})
}

// play asks for audio the way a player does. Every stored object is there, so a
// refusal is about the account.
func (f *addFixture) play(user uuid.UUID, tracks ...int64) int {
	f.t.Helper()
	body, err := json.Marshal(map[string]any{"trackIds": tracks})
	if err != nil {
		f.t.Fatal(err)
	}
	r := httptest.NewRequest(http.MethodPost, "/api/v1/playback/urls", bytes.NewReader(body))
	w := httptest.NewRecorder()
	NewPlaybackHandlers(db.NewTrackRepository(f.db), db.NewLibraryRepository(f.db), everyObject{}).
		CreatePlaybackURLs(w, r.WithContext(context.WithValue(r.Context(), auth.UserContextKey, &auth.UserContext{UserID: user})))
	return w.Code
}

type everyObject struct{}

func (everyObject) StatObject(context.Context, string) (*storage.ObjectInfo, error) {
	return &storage.ObjectInfo{Size: 1, ContentType: "audio/mpeg"}, nil
}

func (everyObject) PresignGetObject(_ context.Context, key string, _ time.Duration) (string, error) {
	return "https://objects.invalid/" + key, nil
}

// Whatever held the old copy has to play afterwards.
func TestAReplacedCopyLeavesNothingSilent(t *testing.T) {
	library := func(f *addFixture) *db.LibraryRepository { return db.NewLibraryRepository(f.db) }
	track := func(f *addFixture, verified bool) (id int64) {
		t.Helper()
		if err := f.db.QueryRow(`INSERT INTO tracks(identity_hash, title, storage_key, mb_recording_id, mb_verified) VALUES ($1, 'upload', 'key', CASE WHEN $3 THEN $2::uuid END, $3) RETURNING id`,
			uuid.NewString(), popOff, verified).Scan(&id); err != nil {
			t.Fatal(err)
		}
		return id
	}
	save := func(f *addFixture, id int64) {
		t.Helper()
		if _, err := library(f).AddTrackToLibrary(t.Context(), f.account, id); err != nil {
			t.Fatal(err)
		}
	}
	pick := func(f *addFixture, id int64) {
		t.Helper()
		song := download.Recording{MBID: popOff, Title: "Pop Off Pop Off", Artist: "KiiiKiii", Chosen: download.ChosenListener}
		if err := library(f).SaveRecording(t.Context(), f.account, "", id, song); err != nil {
			t.Fatal(err)
		}
		if got := f.owned(f.account); got != id {
			t.Fatalf("the song is track %d, want the pick %d", got, id)
		}
	}
	rows := func(f *addFixture, list int64) (ids []int64) {
		t.Helper()
		var places string
		if err := f.db.QueryRow(`SELECT array_agg(track_id ORDER BY position), string_agg(position::text, ',' ORDER BY position) FROM playlist_tracks WHERE playlist_id = $1`, list).
			Scan(pq.Array(&ids), &places); err != nil {
			t.Fatal(err)
		}
		if !strings.HasPrefix("0,1,2,3,4,5", places) {
			t.Errorf("positions = %s", places)
		}
		if code := f.play(f.account, ids...); code != http.StatusOK {
			t.Errorf("playlist %v does not play: %d", ids, code)
		}
		return ids
	}
	entries := func(f *addFixture, binding int64) (ids []int64) {
		t.Helper()
		if err := f.db.QueryRow(`SELECT array_agg(track_id ORDER BY source_order) FROM playlist_source_entries WHERE source_binding_id = $1`, binding).Scan(pq.Array(&ids)); err != nil {
			t.Fatal(err)
		}
		return ids
	}

	t.Run("a playlist from elsewhere, also after its next sync", func(t *testing.T) {
		f := newAddFixture(t)
		other, old, next := track(f, false), track(f, false), track(f, false)
		save(f, other)
		pick(f, old)
		list := f.playlist(other, old)
		var job string
		var binding, entry, item int64
		if err := f.db.QueryRow(`INSERT INTO playlist_source_bindings(playlist_id, user_id, provider, provider_playlist_id, canonical_url) VALUES ($1, $2, 'youtube', 'list', 'https://example.test/list') RETURNING id`,
			list, f.account).Scan(&binding); err != nil {
			t.Fatal(err)
		}
		f.mustExec(`INSERT INTO playlist_source_entries(source_binding_id, provider_entry_id, track_id, source_order) VALUES ($1, 'first', $2, 0), ($1, 'second', $3, 1)`, binding, other, old)
		if err := f.db.QueryRow(`SELECT id FROM playlist_source_entries WHERE provider_entry_id = 'second'`).Scan(&entry); err != nil {
			t.Fatal(err)
		}
		if err := f.db.QueryRow(`INSERT INTO playlist_import_jobs(id, user_id, playlist_id, source_url, status, max_items) VALUES ($1, $2, $3, 'https://example.test/list', 'complete', 10) RETURNING id`,
			uuid.NewString(), f.account, list).Scan(&job); err != nil {
			t.Fatal(err)
		}
		if err := f.db.QueryRow(`INSERT INTO playlist_import_items(import_job_id, source_index, playlist_position, source_id, source_url, title, status, track_id, playlist_source_entry_id, source_bound)
			VALUES ($1, 2, 1, 'second', 'https://example.test/second', 'upload', 'imported', $2, $3, TRUE) RETURNING id`, job, old, entry).Scan(&item); err != nil {
			t.Fatal(err)
		}

		pick(f, next)
		if got := rows(f, list); !slices.Equal(got, []int64{other, next}) {
			t.Errorf("playlist = %v, want %v", got, []int64{other, next})
		}
		f.count(`user_library WHERE user_id = $1`, 2, f.account)
		f.count(`playlist_import_items WHERE id = $1 AND track_id = $2`, 1, item, next)

		// Sync now sends each entry back with the track it had.
		had := entries(f, binding)
		if err := db.NewPlaylistSourceRepository(f.db).ApplyResolvedMapping(t.Context(), &db.PlaylistSourceBinding{
			PlaylistID: list, UserID: f.account, Provider: "youtube", ProviderPlaylistID: "list", CanonicalURL: "https://example.test/list",
		}, []db.ResolvedPlaylistSourceEntry{{ProviderEntryID: "second", TrackID: had[1], SourceOrder: 0}, {ProviderEntryID: "first", TrackID: had[0], SourceOrder: 1}}); err != nil {
			t.Fatal(err)
		}
		if got := rows(f, list); !slices.Equal(got, []int64{next, other}) {
			t.Errorf("playlist after a sync = %v, want %v", got, []int64{next, other})
		}

		// Importing that link once more brings the old upload back as what it is, and the pick stays the song.
		save(f, old)
		if got := f.owned(f.account); got != next {
			t.Errorf("after another import the song is track %d, want %d", got, next)
		}
	})
	t.Run("their own playlist that has both", func(t *testing.T) {
		f := newAddFixture(t)
		old, next, other := track(f, false), track(f, false), track(f, false)
		pick(f, old)
		save(f, next)
		save(f, other)
		list := f.playlist(old, other, next)
		pick(f, next)
		if got := rows(f, list); !slices.Equal(got, []int64{other, next}) {
			t.Errorf("playlist = %v, want %v", got, []int64{other, next})
		}
	})
	t.Run("two verified copies", func(t *testing.T) {
		f := newAddFixture(t)
		one, two, next := track(f, true), track(f, true), track(f, false)
		save(f, one)
		save(f, two)
		list := f.playlist(one, two)
		pick(f, next)
		if got := rows(f, list); !slices.Equal(got, []int64{next}) {
			t.Errorf("playlist = %v, want %v", got, []int64{next})
		}
	})
	// A mix is cut to one file's exact sound, so that file stays for it.
	for _, verified := range []bool{false, true} {
		t.Run(fmt.Sprintf("a saved mix, verified=%t", verified), func(t *testing.T) {
			f := newAddFixture(t)
			old, next, third := track(f, verified), track(f, false), track(f, false)
			save(f, old)
			if !verified {
				pick(f, old)
			}
			list := f.playlist(old)
			mixes := NewMixPlanHandlers(db.NewMixPlanRepository(f.db))
			plan := func(user uuid.UUID) int {
				r := httptest.NewRequest(http.MethodPost, "/api/v1/mix-plans", strings.NewReader(fmt.Sprintf(
					`{"schemaVersion":1,"name":"Mine","clips":[{"clipId":"c","queueItemId":"q","trackId":%d,"sourceStartMs":0,"sourceEndMs":60000,"timelineStartMs":0,"gainDb":0}]}`, old)))
				w := httptest.NewRecorder()
				mixes.CreateMixPlan(w, r.WithContext(context.WithValue(r.Context(), auth.UserContextKey, &auth.UserContext{UserID: user})))
				return w.Code
			}
			if code := plan(f.account); code != http.StatusCreated {
				t.Fatalf("save the mix = %d", code)
			}
			for _, id := range []int64{next, third, next} {
				pick(f, id)
				if got := rows(f, list); !slices.Equal(got, []int64{id}) {
					t.Errorf("playlist = %v, want %v", got, []int64{id})
				}
				if play, again := f.play(f.account, old), plan(f.account); play != http.StatusOK || again != http.StatusCreated {
					t.Errorf("the mix's audio = %d, saving it again = %d", play, again)
				}
				f.count(`user_library WHERE user_id = $1`, 2, f.account)
			}
			pick(f, old)
			f.count(`user_library WHERE user_id = $1`, 1, f.account)
		})
	}
	t.Run("only their own mix", func(t *testing.T) {
		f := newAddFixture(t)
		old, next := track(f, false), track(f, false)
		pick(f, old)
		f.mustExec(`INSERT INTO mix_plans(id, user_id, name, payload) VALUES ($1, $2, 'Theirs', jsonb_build_object('clips', jsonb_build_array(jsonb_build_object('trackId', $3::bigint))))`, uuid.NewString(), f.other, old)
		pick(f, next)
		f.count(`user_library WHERE user_id = $1`, 1, f.account)
	})
}

// Going back to an earlier upload keeps the names typed last.
func TestAPickKeepsTheNamesTypedLast(t *testing.T) {
	f := newAddFixture(t)
	wrong, right := f.upload("WrongPick01", 120, nil), f.upload("RightPick01", 141.3, nil)
	f.run()
	swap := func(link string) int64 {
		t.Helper()
		return f.wait(f.account, f.request(f.account, map[string]any{"url": link}, http.StatusCreated).JobID)
	}
	edit := func(track int64, title string) {
		t.Helper()
		if w := f.put(f.account, fmt.Sprintf("tracks/%d/metadata-override", track), `{"title":`+title+`,"artist":null,"album":null}`); w.Code != http.StatusOK {
			t.Fatalf("edit = %d %s", w.Code, w.Body)
		}
	}
	edit(swap(wrong), `"First Words"`)
	edit(swap(right), `"Newest Words"`)
	swap(wrong)
	wantFields(t, f.song(f.account), map[string]any{"title": "Newest Words", "artist": "KiiiKiii", "source_url": wrong})
	edit(f.owned(f.account), `null`)
	swap(right)
	wantFields(t, f.song(f.account), map[string]any{"title": "Pop Off Pop Off", "source_url": right})
	f.count(`track_metadata_overrides WHERE user_id = $1`, 1, f.account)
}

// After a restart a client knows a download only from these answers.
func TestDownloadsNameTheirSong(t *testing.T) {
	f := newAddFixture(t)
	job := f.request(f.account, map[string]any{"url": f.upload("PickedByMe1", 147, nil)}, http.StatusCreated)
	if w := f.send(f.account, "downloads", map[string]any{"url": f.upload("PlainLink01", 147, nil)}); w.Code >= 300 {
		t.Fatalf("plain link = %d %s", w.Code, w.Body)
	}
	const want = `"recording":{"mbid":"` + popOff + `","title":"Pop Off Pop Off","artist":"KiiiKiii","album":"WhyKiiiKiii","editionMbid":"` + digitalIssue +
		`","coverArtUrl":"` + albumCover + `","durationMs":141285,"chosen":"listener"}`
	for _, path := range []string{"downloads/" + job.JobID, "downloads"} {
		if body := f.send(f.account, path, nil).Body.String(); strings.Count(body, `"recording"`) != 1 || !strings.Contains(body, want) {
			t.Errorf("%s = %s", path, body)
		}
	}
}

// A download can arrive in the Library at the very moment of another request.
func TestArrivalsAndPicksTakeTurns(t *testing.T) {
	f := newAddFixture(t)
	f.db.SetMaxIdleConns(12)
	library := db.NewLibraryRepository(f.db)
	together := func(a, b func()) {
		start := make(chan struct{})
		var done sync.WaitGroup
		for _, run := range []func(){a, b} {
			done.Go(func() { <-start; run() })
		}
		close(start)
		done.Wait()
	}
	song := func(mbid, video string) download.SourceCandidate {
		t.Helper()
		candidate, err := chosenUpload("https://www.youtube.com/watch?v=" + video)
		if err != nil {
			t.Fatal(err)
		}
		candidate.Title = "Song"
		candidate.Recording = &download.Recording{MBID: mbid, Title: "Song", Chosen: download.ChosenListener}
		return candidate
	}
	track := func() int64 {
		t.Helper()
		var id int64
		if err := f.db.QueryRow(`INSERT INTO tracks(identity_hash, title, storage_key) VALUES ($1, 'upload', 'key') RETURNING id`, uuid.NewString()).Scan(&id); err != nil {
			t.Fatal(err)
		}
		return id
	}
	saved := map[bool]int{}
	for round := range 40 {
		mbid, upload := uuid.NewString(), track()
		old, err := f.add.Downloads.CreateRecordingDownload(t.Context(), f.account, song(mbid, "WrongPick01"), "test")
		if err != nil {
			t.Fatal(err)
		}
		var arrival, pick error
		var state db.RecordingDownload
		together(func() {
			arrival = library.SaveRecording(t.Context(), f.account, old.Download.Job.ID, upload, *song(mbid, "WrongPick01").Recording)
		}, func() {
			state, pick = f.add.Downloads.CreateRecordingDownload(t.Context(), f.account, song(mbid, "RightPick01"), "test")
		})
		if pick != nil || state.Download == nil || !slices.Equal(state.Replaced, []string{old.Download.Job.ID}) || arrival != nil && !errors.Is(arrival, download.ErrReplaced) {
			t.Fatalf("round %d: arrival = %v; pick = %+v %v", round, arrival, state, pick)
		}
		saved[arrival == nil]++
		// Whichever came first, the pick is what stays.
		right := track()
		if err := library.SaveRecording(t.Context(), f.account, state.Download.Job.ID, right, *song(mbid, "RightPick01").Recording); err != nil {
			t.Fatal(err)
		}
		owned, err := f.repo.Owned(t.Context(), f.account, []string{mbid})
		if err != nil || owned[mbid] != right {
			t.Fatalf("round %d: owned = %v %v, want %d", round, owned, err, right)
		}
		f.count(`user_library WHERE track_id = $1`, 0, upload)

		one, two, shared := uuid.NewString(), uuid.NewString(), track()
		var errs [2]error
		together(func() {
			errs[0] = library.SaveRecording(t.Context(), f.account, "", shared, *song(one, "FullAlbum01").Recording)
		},
			func() {
				errs[1] = library.SaveRecording(t.Context(), f.account, "", shared, *song(two, "FullAlbum01").Recording)
			})
		var used *download.UploadUsedError
		if (errs[0] == nil) == (errs[1] == nil) || !errors.As(cmp.Or(errs[0], errs[1]), &used) {
			t.Fatalf("round %d: one upload as two songs = %v", round, errs)
		}
	}
	t.Logf("the old download arrived first in %d rounds, the pick in %d", saved[true], saved[false])

	// A worker that read its row just before the pick must not bring it back.
	lifecycle := db.NewSourceSelectionDownloadLifecycle(f.db)
	for round := range 60 {
		mbid := uuid.NewString()
		old, err := f.add.Downloads.CreateRecordingDownload(t.Context(), f.account, song(mbid, "WrongPick01"), "test")
		if err != nil {
			t.Fatal(err)
		}
		job := &download.DownloadJob{ID: old.Download.Job.ID, UserID: f.account.String(), Status: download.StatusDownloading}
		var pick error
		together(func() {
			for range 5 {
				_ = lifecycle.Sync(t.Context(), job)
				_ = lifecycle.Requeue(t.Context(), job, 1)
			}
		}, func() {
			_, pick = f.add.Downloads.CreateRecordingDownload(t.Context(), f.account, song(mbid, "RightPick01"), "test")
		})
		var status string
		if err := f.db.QueryRow(`SELECT status FROM download_jobs WHERE id = $1`, job.ID).Scan(&status); err != nil || pick != nil || status != download.StatusFailed {
			t.Fatalf("round %d: replaced row = %s %v %v", round, status, err, pick)
		}
	}
}

func TestACutReleaseListKeepsTheAlbum(t *testing.T) {
	f := newAddFixture(t)
	link := f.upload("PickedByMe1", 147, nil)
	var releases []any
	for i := range 25 {
		title := fmt.Sprintf("Hits %d", i)
		releases = append(releases, map[string]any{
			"id": uuid.NewString(), "title": title, "status": "Official", "date": fmt.Sprintf("%d-01-01", 1970+i), "country": "DE",
			"release-group": map[string]any{"id": uuid.NewString(), "title": title, "primary-type": "Album", "secondary-types": []string{"Compilation"}},
			"artist-credit": []any{map[string]any{"name": "Various Artists", "artist": map[string]any{"id": "89ad4ac3-39f7-470e-963a-56509c546377", "name": "Various Artists"}}},
			"media": []any{map[string]any{"position": 1, "format": "CD", "track-count": 20, "track-offset": 16, "tracks": []any{
				map[string]any{"id": uuid.NewString(), "position": 17, "number": "17", "title": "Pop Off Pop Off", "length": 141285}}}},
		})
	}
	body, err := json.Marshal(map[string]any{
		"id": popOff, "title": "Pop Off Pop Off", "length": 141285, "video": false, "disambiguation": "", "relations": []any{}, "releases": releases,
		"artist-credit": []any{map[string]any{"name": "KiiiKiii", "joinphrase": "", "artist": map[string]any{"id": "bdbc7927-6ff5-4a64-a2dd-9756323008e1", "name": "KiiiKiii"}}},
	})
	if err != nil {
		t.Fatal(err)
	}
	f.add.Music = musicbrainz.NewClientWithTransport(nil, addTransport(func(r *http.Request) (*http.Response, error) {
		return &http.Response{StatusCode: http.StatusOK, Header: http.Header{}, Body: io.NopCloser(bytes.NewReader(body)), Request: r}, nil
	}))
	f.run()
	job := f.request(f.account, map[string]any{"url": link, "indexRef": f.index("Pop Off Pop Off")}, http.StatusCreated)
	if !slices.Contains(job.Missing, "trackPosition") {
		t.Errorf("missing = %v", job.Missing)
	}
	f.wait(f.account, job.JobID)
	wantFields(t, f.song(f.account), map[string]any{
		"title": "Pop Off Pop Off", "album": "WhyKiiiKiii", "cover_art_url": albumCover, "release_group_mbid": whyKiiiKiii, "release_mbid": nil, "track_number": nil,
	})

	// A metadata file with the album knows where the song is on it.
	job = f.request(f.other, map[string]any{"url": link, "indexRef": f.storeAlbum(uuid.NewString())}, http.StatusCreated)
	if len(job.Missing) != 0 {
		t.Errorf("with the album stored, missing = %v", job.Missing)
	}
	f.wait(f.other, job.JobID)
	wantFields(t, f.song(f.other), savedPopOff)
}

// A worker writes its final failure to the queue first. If the row misses it, the
// dead job must not answer for the song forever.
func TestAJobThatOnlyTheQueueCallsFailedIsReplaced(t *testing.T) {
	f := newAddFixture(t)
	good := map[string]any{"title": "KiiiKiii - Pop Off Pop Off (Official Audio)", "artist": nil, "uploader": "KiiiKiii - Topic"}
	link := f.upload("TopicUpload", 141.3, good)
	f.surface("youtube", "TopicUpload")
	for _, body := range []map[string]any{{}, {"url": link}} {
		dead := f.request(f.account, body, http.StatusCreated)
		if err := f.workers.Queue().UpdateStatus(t.Context(), dead.JobID, download.StatusFailed, 5, "boom"); err != nil {
			t.Fatal(err)
		}
		next := f.request(f.account, body, http.StatusCreated)
		if next.JobID == dead.JobID || next.Status != download.StatusQueued {
			t.Fatalf("add %v after a dead job = %+v", body, next)
		}
		var status, reason string
		if err := f.db.QueryRow(`SELECT status, error FROM download_jobs WHERE id = $1`, dead.JobID).Scan(&status, &reason); err != nil || status != download.StatusFailed || reason != "boom" {
			t.Errorf("dead row = %s %q %v", status, reason, err)
		}
		if again := f.request(f.account, body, http.StatusCreated); again.JobID != next.JobID {
			t.Errorf("repeat = %+v, want job %s", again, next.JobID)
		}
		if err := f.workers.Queue().UpdateStatus(t.Context(), next.JobID, download.StatusFailed, 5, "boom"); err != nil {
			t.Fatal(err)
		}
	}
	last := f.request(f.account, map[string]any{"url": link}, http.StatusCreated)
	f.run()
	f.wait(f.account, last.JobID)
	wantFields(t, f.song(f.account), savedPopOff)
}

func TestAddKeepsTheListenersOwnEdits(t *testing.T) {
	f := newAddFixture(t)
	link := f.upload("PickedByMe1", 147, nil)
	f.run()
	var plain CreateDownloadResponse
	if err := json.Unmarshal(f.send(f.account, "downloads", map[string]any{"url": link}).Body.Bytes(), &plain); err != nil {
		t.Fatal(err)
	}
	track := f.wait(f.account, plain.JobID)
	if w := f.put(f.account, fmt.Sprintf("tracks/%d/metadata-override", track), `{"title":"My Title","artist":null,"album":"My Album"}`); w.Code != http.StatusOK {
		t.Fatalf("edit = %d %s", w.Code, w.Body)
	}
	f.wait(f.account, f.request(f.account, map[string]any{"url": link}, http.StatusCreated).JobID)
	// What they typed stays. What they left alone is now the song's.
	wantFields(t, f.song(f.account), map[string]any{
		"title": "My Title", "artist": "KiiiKiii", "album": "My Album", "track_number": 3, "recording_mbid": popOff, "has_metadata_override": true,
	})
	if w := f.put(f.account, fmt.Sprintf("tracks/%d/metadata-override", track), `{"title":null,"artist":null,"album":null}`); w.Code != http.StatusOK {
		t.Fatalf("reset = %d %s", w.Code, w.Body)
	}
	wantFields(t, f.song(f.account), savedPopOff)
}
