package api

import (
	"context"
	"errors"
	"sync/atomic"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
	"github.com/openmusicplayer/backend/internal/db"
)

func TestHouseholdRadioPresetCoalescingAndRotation(t *testing.T) {
	artist := uuid.NewString()
	old, kept, fresh := catalogSong(artist, "old"), catalogSong(artist, "kept"), catalogSong(artist, "fresh")
	var pulls atomic.Int32
	f, store, pool, _ := radioFixturePool(t, "soundcloud", func(context.Context, string) ([]byte, error) {
		pulls.Add(1)
		return catalogtest.Silence(36), nil
	})
	list := []catalog.Record{old, kept, kept, catalogSong(artist, "already-saved")}
	f.owned(list[3])
	pool.Warm(t.Context(), f.account, "weekly", list)
	pool.Warm(t.Context(), f.account, "weekly", list)
	pool.Warm(t.Context(), f.other, "releases", list[:2])
	f.count("radio_media WHERE priority=1", 2)
	f.count("radio_offers", 4)
	f.count("user_library", 1)
	// The edition can be heard directly: no Radio page, source discovery or
	// interactive stream request is required to trigger the initial capture.
	stop := pool.Start(t.Context())
	defer stop()
	ready := func(n int) {
		t.Helper()
		deadline := time.Now().Add(6 * time.Second)
		for time.Now().Before(deadline) {
			var got int
			if err := f.db.QueryRow(`SELECT count(*) FROM catalog_grants WHERE ready_at IS NOT NULL`).Scan(&got); err != nil {
				t.Fatal(err)
			}
			if got == n {
				return
			}
			time.Sleep(15 * time.Millisecond)
		}
		t.Fatalf("no prefetch for %d picks", n)
	}
	ready(2)
	prefix := "recordings/" + kept.MBID + "/"
	var listing catalog.Sources
	f.request(f.other, prefix+"sources", nil, 200, &listing)
	if len(listing.Sources) != 1 || !listing.Sources[0].CanSave {
		t.Fatal("no reusable recording")
	}
	id := listing.Sources[0].SourceID
	var saved catalog.Receipt
	f.request(f.other, prefix+"save", catalog.Save{SourceID: id}, 200, &saved)
	if !saved.Saved {
		t.Fatal("save was lost")
	}
	pool.Warm(t.Context(), f.account, "weekly", list[:2])
	if pulls.Load() != 2 {
		t.Fatal("repeat read re-fetched a shared file")
	}
	f.mustExec(`UPDATE radio_media SET touched_at=now()-interval '8 days'`)
	f.mustExec(`UPDATE radio_offers SET expires_at=now()-interval '7 days'`)
	f.mustExec(`UPDATE song_downloads SET hold_until=now()-interval '1 second'`)
	pool.Warm(t.Context(), f.account, "weekly", []catalog.Record{fresh})
	ready(3)
	if err := pool.Sweep(t.Context()); err != nil {
		t.Fatal(err)
	}
	f.count("radio_media WHERE recording_id=$1", 0, old.MBID)
	f.count("catalog_grants WHERE track_id=$1", 1, saved.TrackID)
	f.count("user_library WHERE user_id=$1 AND track_id=$2", 0, f.account, saved.TrackID)
	f.count("radio_media WHERE recording_id=$1", 1, fresh.MBID)
	store.Lock()
	defer store.Unlock()
	if len(store.data) != 2 || store.deletes != 1 || pulls.Load() != 3 {
		t.Fatalf("copies %d deleted %d pulls %d", len(store.data), store.deletes, pulls.Load())
	}
}

func TestHouseholdRadioRevocationDuringCapture(t *testing.T) {
	row := catalogSong(uuid.NewString(), "hold")
	started := make(chan struct{})
	release := make(chan struct{})
	advanced := make(chan struct{})
	f, store, pool, origin := radioFixturePool(t, "soundcloud", func(ctx context.Context, k string) ([]byte, error) {
		if k == "https://soundcloud.com/fixture/next" {
			close(advanced)
			<-ctx.Done()
			return nil, ctx.Err()
		}
		close(started)
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-release:
			return catalogtest.Silence(36), nil
		}
	})
	// Only the preset worker accepts priority one. Its next capture witnesses
	// completion of the old publication attempt, even after the offer is gone.
	pool.Warm(t.Context(), f.account, "weekly", []catalog.Record{row})
	var id string
	if err := f.db.QueryRow(`SELECT source_id FROM radio_media WHERE recording_id=$1`, row.MBID).Scan(&id); err != nil {
		t.Fatal(err)
	}
	stop := pool.Start(t.Context())
	defer stop()
	select {
	case <-started:
	case <-time.After(5 * time.Second):
		t.Fatal("no capture")
	}
	if err := f.db.DisconnectRadio(t.Context(), origin); err != nil {
		t.Fatal(err)
	}
	// Reopening an origin must not authorize a receipt from the retired one.
	if _, err := f.db.ConnectRadio(t.Context(), "soundcloud", "new test origin", time.Now().Add(time.Hour)); err != nil {
		t.Fatal(err)
	}
	pool.Warm(t.Context(), f.other, "weekly", []catalog.Record{catalogSong(uuid.NewString(), "next")})
	close(release)
	select {
	case <-advanced:
	case <-time.After(6 * time.Second):
		t.Fatal("preset worker did not finish the retired capture")
	}
	f.request(f.account, "recordings/"+row.MBID+"/stream?sourceId="+id, nil, 404, nil)
	f.count("radio_offers WHERE source_id=$1", 0, id)
	f.count("catalog_grants", 0)
	f.count("radio_media WHERE origin_id IS NOT NULL", 0)
	f.mustExec(`UPDATE song_downloads SET hold_until=now()-interval '1 second'`)
	if err := pool.Sweep(t.Context()); err != nil {
		t.Fatal(err)
	}
	f.count("song_downloads", 0)
	store.Lock()
	defer store.Unlock()
	if len(store.data) != 0 || store.deletes != store.puts {
		t.Fatalf("leaked %d writes, %d deletes", store.puts, store.deletes)
	}
}

type interruptedHouseholdStore struct {
	*householdStore
	fail atomic.Bool
}

func (o *interruptedHouseholdStore) DeleteObject(ctx context.Context, key string) error {
	if o.fail.Swap(false) {
		return errors.New("held deletion")
	}
	return o.householdStore.DeleteObject(ctx, key)
}

func TestHouseholdRadioRetiredKeysCannotDeleteReplacement(t *testing.T) {
	row := catalogSong(uuid.NewString(), "rotation")
	f, store, pool, _ := radioFixturePool(t, "soundcloud", func(context.Context, string) ([]byte, error) { return catalogtest.Silence(36), nil })
	id := offerSongs(t, f, pool, f.account, row)[0]
	stop := pool.Start(t.Context())
	defer stop()
	ctx, cancel := context.WithTimeout(t.Context(), 8*time.Second)
	defer cancel()
	if err := pool.Await(ctx, f.account, row.MBID, id); err != nil {
		t.Fatal(err)
	}
	f.mustExec(`UPDATE radio_media SET touched_at=now()-interval '8 days'`)
	f.mustExec(`UPDATE radio_offers SET expires_at=now()-interval '7 days'`)
	f.mustExec(`UPDATE song_downloads SET hold_until=now()-interval '1 second'`)
	interrupted := &interruptedHouseholdStore{householdStore: store}
	interrupted.fail.Store(true)
	cleanup := db.NewRadioPool(f.db, nil, interrupted, nil, nil)
	if err := cleanup.Sweep(ctx); err == nil {
		t.Fatal("deletion failure ignored")
	}
	f.count("song_downloads WHERE upload_id IS NULL", 1)
	f.count("catalog_grants", 0)
	replacement := offerSongs(t, f, pool, f.account, row)[0]
	if replacement == id {
		t.Fatal("reused expired handle")
	}
	if err := pool.Await(ctx, f.account, row.MBID, replacement); err != nil {
		t.Fatal(err)
	}
	f.mustExec(`UPDATE song_downloads SET hold_until=now()-interval '1 second'`)
	if err := pool.Sweep(ctx); err != nil {
		t.Fatal(err)
	}
	f.count("song_downloads WHERE upload_id IS NULL", 0)
	prefix := "recordings/" + row.MBID + "/stream?sourceId="
	f.request(f.account, prefix+id, nil, 404, nil)
	f.request(f.account, prefix+replacement, nil, 200, nil)
	store.Lock()
	defer store.Unlock()
	if len(store.data) != 1 || store.deletes != 1 || store.puts != 2 {
		t.Fatalf("wrong object retired: %d/%d", store.puts, store.deletes)
	}
}

func TestHouseholdRadioUsesOtherProviderBeforeDuplicateUploads(t *testing.T) {
	song := catalogSong(uuid.NewString(), "signal")
	f, store, _, _ := radioFixturePool(t, "youtube", nil)
	if _, err := f.db.ConnectRadio(t.Context(), "soundcloud", "signal", time.Now().Add(time.Hour)); err != nil {
		t.Fatal(err)
	}
	const first = "https://www.youtube.com/watch?v=abcdefghijk"
	const other = "https://soundcloud.com/fixture/signal"
	lookup := func(_ context.Context, rec catalog.Record) ([]catalog.Source, bool) {
		var out []catalog.Source
		for _, address := range []string{first, "https://music.youtube.com/watch?v=abcdefghijk", "https://www.youtube.com/watch?v=9876543210a", other} {
			link, _ := catalog.Link(rec.MBID, address, true)
			out = append(out, link)
		}
		return out, false
	}
	calls := make(chan string, 4)
	audio := catalogtest.Silence(36)
	pool := db.NewRadioPool(f.db, nil, store, lookup, fixtureAcquirer(f, store, func(_ context.Context, address string) ([]byte, error) {
		calls <- address
		if address != other {
			return nil, catalog.ErrNotFound
		}
		return audio, nil
	}))
	id := offerSongs(t, f, pool, f.account, song)[0]
	stop := pool.Start(t.Context())
	defer stop()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if err := pool.Await(ctx, f.account, song.MBID, id); err != nil {
		t.Fatal(err)
	}
	if len(calls) != 2 || <-calls != first || <-calls != other {
		t.Fatal("unexpected upload order")
	}
	link, _ := catalog.Link(song.MBID, other, true)
	f.count("radio_media WHERE provider_source=$1", 1, link.SourceID)
}

func TestHouseholdRadioExpiredOriginCanBeReplacedWithoutReopeningIt(t *testing.T) {
	f, _, _, origin := radioFixturePool(t, "local", nil)
	until := time.Now().Add(time.Hour)
	if _, err := f.db.ConnectRadio(t.Context(), "local", "different terms", until); err == nil {
		t.Fatal("active approval was replaced")
	}
	f.mustExec(`UPDATE radio_origins SET expires_at=now()-interval '1 second'`)
	next, err := f.db.ConnectRadio(t.Context(), "local", "different terms", until)
	if err != nil || next == origin {
		t.Fatalf("replacement: %s %v", next, err)
	}
	f.count("radio_origins WHERE enabled AND id=$1", 1, next)
	f.count("radio_origins WHERE NOT enabled AND id=$1", 1, origin)
}
