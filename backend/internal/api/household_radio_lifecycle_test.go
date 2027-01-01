package api

import (
	"bytes"
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"sync/atomic"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/radio"
)

func radioFixturePool(t *testing.T, provider string, capture func(context.Context, string) ([]byte, error)) (*catalogFixture, *householdStore, *db.RadioPool, string) {
	t.Helper()
	f := newCatalogFixture(t, CatalogOptions{})
	store := &householdStore{data: map[string][]byte{}}
	search := func(_ context.Context, rec catalog.Record) ([]catalog.Source, bool) {
		link, ok := catalog.Link(rec.MBID, "https://soundcloud.com/fixture/"+rec.Title, true)
		if !ok {
			return nil, true
		}
		return []catalog.Source{link}, false
	}
	pool := db.NewRadioPool(f.db, nil, store, search, fixtureAcquirer(f, store, capture))
	f.router.catalog.Pool = pool
	f.router.catalog.Objects = store
	expires := time.Now().UTC().Truncate(time.Second).Add(30 * 24 * time.Hour)
	origin, err := f.db.ConnectRadio(t.Context(), provider, "generated test signal", expires)
	if err != nil {
		t.Fatal(err)
	}
	if again, err := f.db.ConnectRadio(t.Context(), provider, "generated test signal", expires); err != nil || again != origin {
		t.Fatalf("connect retry: %v, %v", again, err)
	}
	return f, store, pool, origin
}

func offerSongs(t *testing.T, f *catalogFixture, pool *db.RadioPool, user uuid.UUID, songs ...catalog.Record) []string {
	t.Helper()
	var page []radio.Match
	for _, rec := range songs {
		page = append(page, radio.Match{Candidate: radio.Candidate{Recording: &catalog.Entry{Identity: rec.Identity}, Proposal: &rec}})
	}
	out, err := db.NewLibraryRepository(f.db).WithRadioPool(pool).OfferRadio(t.Context(), user, page)
	if err != nil {
		t.Fatal(err)
	}
	var ids []string
	for _, m := range out {
		ids = append(ids, m.Candidate.Recording.SourceID)
	}
	return ids
}

func TestHouseholdRadioSkipAndNextWhileLookaheadIsBusy(t *testing.T) {
	artist := uuid.NewString()
	var songs []catalog.Record
	for _, title := range []string{"one", "two", "pass", "skip", "next"} {
		songs = append(songs, catalogSong(artist, title))
	}
	audio := catalogtest.Silence(36)
	started := make(chan string, 10)
	held := make(chan struct{})
	prefix := "https://soundcloud.com/fixture/"
	f, _, pool, _ := radioFixturePool(t, "soundcloud", func(ctx context.Context, k string) ([]byte, error) {
		started <- k
		if k == prefix+"one" || k == prefix+"two" {
			select {
			case <-held:
			case <-ctx.Done():
				return nil, ctx.Err()
			}
		}
		return audio, nil
	})
	ids := offerSongs(t, f, pool, f.account, songs...)
	if len(ids) != len(songs) {
		t.Fatalf("offer count %d", len(ids))
	}
	f.count("radio_media WHERE priority=2", 2)
	f.count("radio_media WHERE priority=0", 3)
	stop := pool.Start(t.Context())
	defer stop()
	wait := func() string {
		t.Helper()
		select {
		case key := <-started:
			return key
		case <-time.After(5 * time.Second):
			t.Fatal("missing capture")
			return ""
		}
	}
	first, second := wait(), wait()
	if !((first == prefix+"one" && second == prefix+"two") || (first == prefix+"two" && second == prefix+"one")) {
		t.Fatalf("lookahead: %v %v", first, second)
	}
	// A tap can overtake both speculative fetches. It must not drain every
	// intervening song or wait for another listener to release a worker.
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if err := pool.Await(ctx, f.account, songs[3].MBID, ids[3]); err != nil {
		t.Fatal(err)
	}
	if got := wait(); got != prefix+"skip" {
		t.Fatalf("skip chose %q", got)
	}
	f.count("radio_media WHERE recording_id=$1 AND priority=2", 1, songs[4].MBID)
	f.count("radio_media WHERE recording_id=$1 AND priority=0", 1, songs[2].MBID)
	f.count("catalog_grants", 1)
	f.count("user_library", 0)
	close(held)
	if got := wait(); got != prefix+"next" {
		t.Fatalf("after skip: %q", got)
	}
	stream := "recordings/" + songs[3].MBID + "/stream?sourceId=" + ids[3]
	if w := f.request(f.account, stream, nil, 200, nil); !bytes.Equal(audio, w.Body.Bytes()) {
		t.Fatal("wrong song bytes after skip")
	}
}

func TestHouseholdRadioRejectShortAudioAndRecoverLease(t *testing.T) {
	song := catalogSong(uuid.NewString(), "short")
	var calls atomic.Int32
	f, store, pool, _ := radioFixturePool(t, "soundcloud", func(context.Context, string) ([]byte, error) {
		if calls.Add(1) == 1 {
			return catalogtest.Silence(15), nil
		}
		return catalogtest.Silence(36), nil
	})
	id := offerSongs(t, f, pool, f.account, song)[0]
	f.mustExec(`UPDATE radio_media SET lease=gen_random_uuid(),lease_until=now()-interval '1 minute'`)
	stop := pool.Start(t.Context())
	defer stop()
	ctx, cancel := context.WithTimeout(t.Context(), 6*time.Second)
	defer cancel()
	if err := pool.Await(ctx, f.account, song.MBID, id); !errors.Is(err, catalog.ErrNotFound) {
		t.Fatalf("excerpt error=%v", err)
	}
	f.count("catalog_grants", 0)
	f.count("radio_media WHERE lease IS NULL AND retry_at>now()", 1)
	if len(offerSongs(t, f, pool, f.account, song)) != 0 || calls.Load() != 1 {
		t.Fatal("known bad match retried")
	}
	f.mustExec(`UPDATE radio_media SET retry_at=now()-interval '1 minute'`)
	ids := offerSongs(t, f, pool, f.account, song)
	if len(ids) != 1 || ids[0] != id {
		t.Fatal("retry lost recording")
	}
	if err := pool.Await(ctx, f.account, song.MBID, id); err != nil {
		t.Fatal(err)
	}
	store.Lock()
	defer store.Unlock()
	if store.puts != 1 || calls.Load() != 2 {
		t.Fatalf("puts=%d calls=%d", store.puts, calls.Load())
	}
}

func TestHouseholdRadioLocalEligibilityBeforeCutoff(t *testing.T) {
	f, _, pool, origin := radioFixturePool(t, "local", nil)
	guest, lead := uuid.NewString(), uuid.NewString()
	seed := catalogSong(lead, "Duet")
	seed.ArtistMBIDs = append(seed.ArtistMBIDs, guest)
	f.importRows(0, 1, seed)
	data := catalogtest.Silence(36)
	pin := fmt.Sprintf("sha256:%x", sha256.Sum256(data))
	id := func(n int) string { return fmt.Sprintf("10000000-0000-4000-8000-%012d", n) }
	const last = radio.CandidateLimit + 1
	for i := 1; i <= last; i++ {
		artist := guest
		if i == last {
			artist = lead
		}
		if _, err := pool.AttachRadio(t.Context(), origin, id(i), artist, fmt.Sprintf("Solo %d", i), seed.Artist, pin, data); err != nil {
			t.Fatal(err)
		}
	}
	repo := db.NewLibraryRepository(f.db).WithRadioPool(pool)
	check := func(label string, user uuid.UUID, first, count int, exclude ...string) {
		t.Helper()
		req, err := radio.NewContextRequest(nil, nil, 1, radio.Playlist, radio.Context{Kind: "song", Sources: "catalog", SeedMBID: seed.MBID, ExcludeMBIDs: exclude})
		if err != nil {
			t.Fatal(err)
		}
		_, rows, err := repo.RadioCandidates(t.Context(), user, req)
		if err != nil || len(rows) != count {
			t.Errorf("%s: want %d proposals, got %d: %v", label, count, len(rows), err)
			return
		}
		for i, row := range rows {
			if row.Proposal == nil || row.Proposal.MBID != id(first+i) {
				t.Errorf("%s: proposal %d: want %s, got %+v", label, i, id(first+i), row.Proposal)
				return
			}
		}
	}
	f.mustExec(`INSERT INTO weekly_profiles(user_id,state) VALUES($1,$2)`, f.account, `{"Artists":{"`+guest+`":{"blocked":true}}}`)
	check("blocked guest", f.account, last, 1)
	check("excluded lead", f.account, last, 0, id(last))
	f.mustExec(`UPDATE radio_media SET record=jsonb_set(record,'{artistMbids}',jsonb_build_array($1::text,$2::text)) WHERE recording_id<$3`, lead, guest, id(last))
	check("blocked secondary credit", f.account, last, 1)
	check("other listener", f.other, 1, radio.CandidateLimit)
	check("excluded first recording", f.other, 2, radio.CandidateLimit, id(1))
	f.mustExec(`INSERT INTO catalog_source_rejections(user_id,recording_id,source_id)
		SELECT $1,recording_id,provider_source FROM radio_media WHERE recording_id=$2`, f.other, id(1))
	check("rejected source", f.other, 2, radio.CandidateLimit)
	f.mustExec(`UPDATE catalog_grants SET revoked_at=now() WHERE recording_id=$1`, id(2))
	check("revoked grant", f.other, 3, radio.CandidateLimit-1)
}

func TestHouseholdRadioLocalIntakeRejectionAndRetirement(t *testing.T) {
	f, store, pool, origin := radioFixturePool(t, "local", nil)
	song := catalogSong(uuid.NewString(), "Signal")
	data := catalogtest.Silence(36)
	attach := func(pin string) (string, error) {
		return pool.AttachRadio(t.Context(), origin, song.MBID, song.ArtistMBIDs[0], song.Title, song.Artist, pin, data)
	}
	if _, err := attach(fmt.Sprintf("sha256:%064d", 1)); err == nil {
		t.Fatal("unreviewed bytes accepted")
	}
	pin := fmt.Sprintf("sha256:%x", sha256.Sum256(data))
	id, err := attach(pin)
	if err != nil {
		t.Fatal(err)
	}
	if again, err := attach(pin); err != nil || id != again {
		t.Fatalf("intake retry: %v, %v", again, err)
	}
	path := "recordings/" + song.MBID + "/"
	stream := path + "stream?sourceId=" + id
	f.request(f.other, stream, nil, 404, nil)
	for _, u := range []uuid.UUID{f.account, f.other} {
		if got := offerSongs(t, f, pool, u, song); len(got) != 1 || got[0] != id {
			t.Fatalf("local source %v", got)
		}
		f.request(u, path+"sources", nil, 200, nil)
	}
	f.request(f.account, path+"reject", map[string]string{"sourceId": id}, 200, nil)
	f.request(f.account, stream, nil, 404, nil)
	f.request(f.other, stream, nil, 200, nil)
	var sources catalog.Sources
	f.request(f.account, path+"sources", nil, 200, &sources)
	if len(sources.Sources) != 0 || len(sources.HiddenSources) != 1 {
		t.Fatalf("rejection was lost: %+v", sources)
	}
	f.request(f.account, path+"restore", map[string]string{"sourceId": id, "rejectionId": sources.HiddenSources[0].RejectionID}, 200, nil)
	f.request(f.account, stream, nil, 200, nil)
	f.mustExec(`UPDATE radio_media SET touched_at=now()-interval '10 days'`)
	if err := pool.Sweep(t.Context()); err != nil {
		t.Fatal(err)
	}
	f.count("catalog_grants", 1)
	if err := f.db.DisconnectRadio(t.Context(), origin); err != nil {
		t.Fatal(err)
	}
	f.request(f.other, stream, nil, 404, nil)
	f.request(f.account, path+"save", catalog.Save{SourceID: id}, 404, nil)
	f.mustExec(`UPDATE radio_offers SET expires_at=now()-interval '8 days'`)
	if err := pool.Sweep(t.Context()); err != nil {
		t.Fatal(err)
	}
	f.count("catalog_grants", 0)
	f.count("radio_media", 0)
	f.count("radio_retirements", 0)
	store.Lock()
	defer store.Unlock()
	if store.puts != 1 || store.deletes != 1 || len(store.data) != 0 {
		t.Fatalf("wrong cleanup: %d/%d", store.puts, store.deletes)
	}
}

func TestHouseholdRadioLookaheadReplacesMissWithoutDrainingPage(t *testing.T) {
	artist := uuid.NewString()
	var songs []catalog.Record
	for _, title := range []string{"one", "two", "three", "four", "five"} {
		songs = append(songs, catalogSong(artist, title))
	}
	ready := make(chan struct{}, 1)
	audio := catalogtest.Silence(36)
	f, _, pool, _ := radioFixturePool(t, "soundcloud", func(_ context.Context, key string) ([]byte, error) {
		if key == "https://soundcloud.com/fixture/three" {
			ready <- struct{}{}
			return audio, nil
		}
		return nil, catalog.ErrNotFound
	})
	ids := offerSongs(t, f, pool, f.account, songs...)
	stop := pool.Start(t.Context())
	defer stop()
	select {
	case <-ready:
	case <-time.After(4 * time.Second):
		t.Fatal("miss never started substitute before a listener requested it")
	}
	for _, i := range []int{0, 1} {
		ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
		err := pool.Await(ctx, f.account, songs[i].MBID, ids[i])
		cancel()
		if !errors.Is(err, catalog.ErrNotFound) {
			t.Fatalf("miss %d: %v", i, err)
		}
	}
	f.count("radio_media WHERE recording_id=$1 AND priority=0 AND lease IS NULL AND retry_at IS NULL", 1, songs[4].MBID)
	f.request(f.account, "recordings/"+songs[2].MBID+"/stream?sourceId="+ids[2], nil, 200, nil)
}

func TestHouseholdRadioAttachCanCompleteMatchingPendingOffer(t *testing.T) {
	f, _, pool, _ := radioFixturePool(t, "soundcloud", nil)
	song := catalogSong(uuid.NewString(), "unavailable")
	song.Album = "Original"
	song.DurationMS += 250
	id := offerSongs(t, f, pool, f.account, song)[0]
	f.mustExec(`UPDATE radio_media SET priority=0,retry_at=now()+interval '1 hour'`)
	origin, err := f.db.ConnectRadio(t.Context(), "local", "lab signal", time.Now().Add(time.Hour))
	if err != nil {
		t.Fatal(err)
	}
	attach := func(artist string, seconds int) (string, error) {
		audio := catalogtest.Silence(seconds)
		return pool.AttachRadio(t.Context(), origin, song.MBID, artist, song.Title, song.Artist, fmt.Sprintf("sha256:%x", sha256.Sum256(audio)), audio)
	}
	if _, err := attach(uuid.NewString(), 36); err == nil {
		t.Fatal("mismatched credit replaced a pending song")
	}
	if _, err := attach(song.ArtistMBIDs[0], 15); err == nil {
		t.Fatal("short signal replaced a pending song")
	}
	for range 2 {
		if got, err := attach(song.ArtistMBIDs[0], 36); err != nil || got != id {
			t.Fatalf("attach: got %q err %v", got, err)
		}
	}
	f.count("radio_media WHERE record->>'album'='Original' AND retry_at IS NULL AND lease IS NULL", 1)
	f.count("catalog_grants", 1)
	f.request(f.account, "recordings/"+song.MBID+"/stream?sourceId="+id, nil, 200, nil)
}

func TestHouseholdRadioSkipRechecksOfferDuringWait(t *testing.T) {
	f, _, pool, _ := radioFixturePool(t, "soundcloud", nil)
	song := catalogSong(uuid.NewString(), "withheld")
	id := offerSongs(t, f, pool, f.account, song)[0]
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- pool.Await(ctx, f.account, song.MBID, id) }()
	var updated bool
	for !updated && ctx.Err() == nil {
		err := f.db.QueryRowContext(ctx, `WITH expired AS (UPDATE radio_offers o SET expires_at=now() FROM radio_media m WHERE o.source_id=m.source_id AND m.priority=3 RETURNING 1) SELECT EXISTS(SELECT 1 FROM expired)`).Scan(&updated)
		if err != nil {
			t.Fatal(err)
		}
		if !updated {
			time.Sleep(10 * time.Millisecond)
		}
	}
	if err := <-done; !errors.Is(err, catalog.ErrNotFound) {
		t.Fatalf("ended on deadline rather than offer loss: %v", err)
	}
}
