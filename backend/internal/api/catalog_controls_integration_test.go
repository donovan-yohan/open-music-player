package api

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
	"github.com/openmusicplayer/backend/internal/storage"
)

func TestCatalogReservationAndWithdrawal(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	ctx := context.Background()
	user := f.account
	row := catalogSong(uuid.NewString(), "Reviewed")
	other := catalogSong(uuid.NewString(), "Wrong copy")
	f.importRows(0, 1, row, other)
	b := catalogtest.Silence(36)
	a := catalog.Audio{SourceID: uuid.NewString(), RecordingID: row.MBID, Key: storage.NewCatalogKey(), SHA256: fmt.Sprintf("sha256:%x", sha256.Sum256(b)), Size: int64(len(b)), Frames: 36 * 48000, Rate: 48000, Expires: time.Now().UTC().Add(time.Hour).Truncate(time.Second), CanSave: true}
	for _, edit := range []func(*catalog.Audio){func(x *catalog.Audio) { x.Key = "private/secret.mp3" }, func(x *catalog.Audio) { x.Expires = time.Now().Add(-time.Second) }, func(x *catalog.Audio) { x.Frames /= 2 }, func(x *catalog.Audio) { x.RecordingID = uuid.NewString() }} {
		bad := a
		edit(&bad)
		if _, _, err := f.repo.ReserveAudio(ctx, bad, "approved"); err == nil {
			t.Error("invalid binding accepted")
		}
	}
	f.count("catalog_grants", 0)
	reserved, fresh, err := f.repo.ReserveAudio(ctx, a, "approved")
	if err != nil || !fresh || reserved != a {
		t.Fatal("initial admission", fresh, err)
	}
	retry := a
	retry.Key = storage.NewCatalogKey()
	if receipt, newPut, err := f.repo.ReserveAudio(ctx, retry, "approved"); err != nil || newPut || receipt != reserved {
		t.Fatal("uncertain receipt reused incorrectly")
	}
	if _, _, err := f.repo.ReserveAudio(ctx, retry, "different approval"); err == nil {
		t.Fatal("changed review cannot resume original put")
	}
	prefix := "recordings/" + row.MBID + "/"
	stream := prefix + "stream?sourceId=" + a.SourceID
	f.request(user, stream, nil, 404, nil)
	if err := f.repo.ActivateAudio(ctx, reserved, f.objects); err == nil {
		t.Fatal("missing audio marked ready")
	}
	f.objects.data[a.Key] = b
	f.request(user, stream, nil, 404, nil)
	if err := f.repo.ActivateAudio(ctx, reserved, f.objects); err != nil {
		t.Fatal(err)
	}
	f.request(user, stream, nil, 200, nil)
	f.request(user, "recordings/"+other.MBID+"/stream?sourceId="+a.SourceID, nil, 404, nil)
	b[len(b)-1] ^= 1
	f.request(user, stream, nil, 409, nil)
	f.request(user, prefix+"save", catalog.Save{SourceID: a.SourceID}, 409, nil)
	b[len(b)-1] ^= 1
	f.objects.afterRead = func() {
		f.objects.afterRead = nil
		if err := f.repo.Revoke(ctx, row.MBID, a.SourceID); err != nil {
			t.Fatal(err)
		}
	}
	f.request(user, stream, nil, 404, nil)
	if err := f.repo.ActivateAudio(ctx, reserved, f.objects); err == nil {
		t.Fatal("activation resurrected revoked source")
	}
	second := f.grant(row, true)
	f.objects.afterRead = func() {
		f.objects.afterRead = nil
		if err := f.repo.Revoke(ctx, row.MBID, second.SourceID); err != nil {
			t.Fatal(err)
		}
	}
	f.request(user, prefix+"save", catalog.Save{SourceID: second.SourceID}, 404, nil)
	f.count("tracks", 0)
	f.count("user_library", 0)
	// Same title and same recording ID are insufficient after the audio changed.
	third := f.grant(row, true)
	fourth := f.grant(row, true)
	var set catalog.Sources
	f.request(user, prefix+"sources", nil, 200, &set)
	if len(set.Sources) != 2 {
		t.Fatal(set)
	}
	f.request(user, prefix+"reject", map[string]string{"sourceId": third.SourceID}, 200, nil)
	f.request(user, prefix+"sources", nil, 200, &set)
	if len(set.Sources) != 1 || set.Recording.SourceID != fourth.SourceID {
		t.Fatal("wrong copy rejected", set)
	}
	f.request(user, prefix+"stream?sourceId="+third.SourceID, nil, 404, nil)
	f.request(f.other, prefix+"stream?sourceId="+third.SourceID, nil, 200, nil)
	var receipt catalog.Receipt
	f.request(user, prefix+"save", catalog.Save{SourceID: fourth.SourceID}, 200, &receipt)
	f.count("tracks WHERE storage_key=$1", 1, fourth.Key)
	if _, err := f.db.Exec(`UPDATE tracks SET mb_recording_id=$1 WHERE id=$2`, other.MBID, receipt.TrackID); err == nil {
		t.Fatal("accepted edition change on a kept source")
	}
	f.request(user, prefix+"stream?sourceId="+fourth.SourceID, nil, 200, nil)
	f.request(f.other, prefix+"save", catalog.Save{SourceID: fourth.SourceID}, 200, nil)
	f.count("tracks", 1)
	f.count("user_library", 2)
	f.count("download_jobs", 0)
}

func TestCatalogSimultaneousKeepAndPlaylistLock(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	row := catalogSong(uuid.NewString(), "Concurrent save")
	f.importRows(0, 1, row)
	a := f.grant(row, true)
	id := f.playlist()
	choice := catalog.Save{SourceID: a.SourceID, PlaylistID: id}
	// A visibility change accepted while a tap is in flight fences *both* writes.
	tx, err := f.db.BeginTx(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	var pid int
	if err = tx.QueryRowContext(ctx, `UPDATE playlists SET is_public=true WHERE id=$1 RETURNING pg_backend_pid()`, id).Scan(&pid); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { _, err := f.repo.Save(ctx, f.account, row.MBID, choice, a); done <- err }()
	ticker := time.NewTicker(10 * time.Millisecond)
	defer ticker.Stop()
	for {
		var waiting bool
		if err = f.db.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND $1=ANY(pg_blocking_pids(pid)))`, pid).Scan(&waiting); err != nil {
			t.Fatal(err)
		}
		if waiting {
			break
		}
		select {
		case err := <-done:
			t.Fatalf("save completed before visibility: %v", err)
		case <-ctx.Done():
			t.Fatal("no playlist row lock observed")
		case <-ticker.C:
		}
	}
	if err = tx.Commit(); err != nil {
		t.Fatal(err)
	}
	if err = <-done; !errors.Is(err, catalog.ErrNotFound) {
		t.Fatalf("save did not observe final visibility: %v", err)
	}
	f.count("user_library", 0)
	f.count("tracks", 0)
	f.count("playlist_tracks", 0)
	f.mustExec(`UPDATE playlists SET is_public=false WHERE id=$1`, id)
	var wg sync.WaitGroup
	type result struct {
		r catalog.Receipt
		e error
	}
	replies := make(chan result, 6)
	for range 6 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			r, e := f.repo.Save(ctx, f.account, row.MBID, choice, a)
			replies <- result{r, e}
		}()
	}
	wg.Wait()
	close(replies)
	created := 0
	var track int64
	for result := range replies {
		r := result.r
		if result.e != nil || r.Saved != r.Added || r.TrackID == 0 || track != 0 && r.TrackID != track {
			t.Fatal(result)
		}
		track = r.TrackID
		if r.Saved {
			created++
		}
	}
	if created != 1 {
		t.Fatal("first saves", created)
	}
	f.count("tracks", 1)
	f.count("user_library", 1)
	f.count("playlist_tracks", 1)
}

func TestCatalogRepresentativePlaylistAndSimilarity(t *testing.T) {
	const algorithm = "fixture-artist-algorithm"
	f := newCatalogFixture(t, CatalogOptions{SimilarArtistAlgorithm: algorithm})
	user := f.account
	var rows []catalog.Record
	var ids []int64
	for i := range 19 {
		s := catalogSong(uuid.NewString(), fmt.Sprintf("Sample %d", i))
		rows = append(rows, s)
		ids = append(ids, f.owned(s))
	}
	first, last := rows[0], rows[len(rows)-1]
	anchor := first.ArtistMBIDs[0]
	// One unsampled playlist identity also matches the first seed. It is not
	// allowed back through the recommendation window even as a different copy.
	rows[1].ArtistMBIDs = []string{anchor}
	colleague := uuid.NewString()
	blocked := uuid.NewString()
	unrelated := uuid.NewString()
	a := catalogSong(anchor, "Beginning")
	b := catalogSong(last.ArtistMBIDs[0], "Tail")
	c := catalogSong(colleague, "Related artist")
	d := catalogSong(blocked, "Blocked")
	e := catalogSong(unrelated, "Same key")
	artist := catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, MBID: anchor, Title: "Artist"}, RelatedMBIDs: []string{blocked}}
	rows = append(rows, a, b, c, d, e, artist)
	f.importRows(0, 1, rows...)
	p := f.playlist(ids...)
	for _, s := range []catalog.Record{a, b, c, d, e} {
		f.grant(s, true)
	}
	f.mustExec(`INSERT INTO mb_listenbrainz_similar_artists(artist_mbid,algorithm,payload) VALUES ($1,$2,$3)`, anchor, algorithm, `[{"artist_mbid":"`+colleague+`","score":12}]`)
	f.mustExec(`INSERT INTO weekly_profiles(user_id,state) VALUES($1,$2)`, user, `{"Artists":{"`+blocked+`":{"blocked":true}}}`)
	f.mustExec(`INSERT INTO mb_acousticbrainz(recording_mbid,bpm,camelot) VALUES($1,120,'6A'),($2,123,'6A')`, first.MBID, e.MBID)
	var page catalog.Page
	in := catalog.Recommendation{Mode: "playlist", PlaylistID: p}
	f.request(user, "recommendations", in, 200, &page)
	matches := map[string]string{}
	for _, x := range page.Results {
		matches[x.MBID] = x.Reason
	}
	if len(matches) != 4 || !strings.HasPrefix(matches[a.MBID], "More by") || !strings.HasPrefix(matches[b.MBID], "More by") || !strings.HasPrefix(matches[c.MBID], "Related to") || matches[e.MBID] != "Similar tempo and key" {
		t.Fatalf("seeds, similarity, exclusions: %v", matches)
	}
	f.mustExec(`UPDATE mb_listenbrainz_similar_artists SET algorithm='other'`)
	in.ExcludeMBIDs = []string{a.MBID, b.MBID, e.MBID}
	f.request(user, "recommendations", in, 200, &page)
	if len(page.Results) != 0 {
		t.Fatal("wrong algorithm, negative or duplicate leaked", page)
	}
	f.count("user_library", len(ids))
	f.count("playlist_tracks", len(ids))
	for _, body := range []string{`{"mode":"playlist"}`, `{"mode":"radio","seedTrackIds":[]}`, `{"mode":"radio","seedTrackIds":[1,1]}`, `{"mode":"playlist","playlistId":1,"seedMbid":"` + a.MBID + `"}`, `{"mode":"radio","seedMbid":"` + a.MBID + `","limit":21}`} {
		f.request(user, "recommendations", body, 400, nil)
	}
}

func TestCatalogDelayedSourceLookupCannotCrossEdit(t *testing.T) {
	song := catalogSong(uuid.NewString(), "Before")
	replacement := song
	replacement.Title = "After"
	var f *catalogFixture
	f = newCatalogFixture(t, CatalogOptions{Lookup: func(_ context.Context, r catalog.Record) ([]catalog.Source, bool) {
		if r.Title != "Before" {
			t.Fatal(r.Title)
		}
		f.importRows(1, 2, replacement)
		return []catalog.Source{{URL: "https://soundcloud.com/fixture/another", Match: "candidate"}}, false
	}})
	f.importRows(0, 1, song)
	path := "recordings/" + song.MBID + "/sources"
	f.request(f.account, path+"?lookup=providers", nil, 409, nil)
	var current catalog.Sources
	f.request(f.account, path, nil, 200, &current)
	if current.Recording.Title != "After" || len(current.Sources) != 0 {
		b, _ := json.Marshal(current)
		t.Fatal(string(b))
	}
}
