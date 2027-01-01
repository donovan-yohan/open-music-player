package api

import (
	"context"
	"crypto/sha256"
	"fmt"
	"sync/atomic"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
)

func TestHouseholdRadioPendingOfferDoesNotCrossOriginChange(t *testing.T) {
	for _, mode := range []string{"disconnect", "expiry"} {
		t.Run(mode, func(t *testing.T) {
			ctx := t.Context()
			var captures atomic.Int32
			f, _, pool, origin := radioFixturePool(t, "soundcloud", func(context.Context, string) ([]byte, error) {
				captures.Add(1)
				return catalogtest.Silence(36), nil
			})
			song := catalogSong(uuid.NewString(), "waiting")
			old := offerSongs(t, f, pool, f.account, song)[0]
			f.count(`radio_media WHERE source_id=$1 AND priority>0 AND origin_id IS NULL`, 1, old)
			if mode == "expiry" {
				f.mustExec(`UPDATE radio_origins SET expires_at=now()-interval '1 second' WHERE id=$1`, origin)
			} else if err := f.db.DisconnectRadio(ctx, origin); err != nil {
				t.Fatal(err)
			}
			replacement, err := f.db.ConnectRadio(ctx, "soundcloud", "new signal approval", time.Now().Add(time.Hour))
			if err != nil || replacement == origin {
				t.Fatalf("replacement: %s %v", replacement, err)
			}
			stop := pool.Start(ctx)
			defer stop()
			path := "recordings/" + song.MBID + "/stream?sourceId="
			f.request(f.account, path+old, nil, 404, nil)
			if captures.Load() != 0 {
				t.Fatal("pending request used the new origin")
			}
			next := offerSongs(t, f, pool, f.other, song)
			if len(next) != 1 || next[0] == old {
				t.Fatalf("fresh offer: %v", next)
			}
			f.request(f.other, path+next[0], nil, 200, nil)
			f.request(f.account, path+next[0], nil, 404, nil)
			f.request(f.account, path+old, nil, 404, nil)
			if captures.Load() != 1 {
				t.Fatalf("captures: %d", captures.Load())
			}
		})
	}
}

func TestHouseholdRadioKeptCopySurvivesOriginReplacement(t *testing.T) {
	for _, mode := range []string{"disconnect", "expiry"} {
		t.Run(mode, func(t *testing.T) {
			ctx := t.Context()
			f, store, pool, origin := radioFixturePool(t, "local", nil)
			song := catalogSong(uuid.NewString(), "pinned")
			data := catalogtest.Silence(36)
			attach := func(id string) string {
				t.Helper()
				source, err := pool.AttachRadio(ctx, id, song.MBID, song.ArtistMBIDs[0], song.Title, song.Artist, fmt.Sprintf("sha256:%x", sha256.Sum256(data)), data)
				if err != nil {
					t.Fatal(err)
				}
				return source
			}
			first := attach(origin)
			path := "recordings/" + song.MBID + "/"
			for _, user := range []uuid.UUID{f.account, f.other} {
				if ids := offerSongs(t, f, pool, user, song); len(ids) != 1 || ids[0] != first {
					t.Fatalf("initial offer: %v", ids)
				}
			}
			var saved catalog.Receipt
			f.request(f.account, path+"save", map[string]any{"sourceId": first, "like": true}, 200, &saved)
			if mode == "expiry" {
				f.mustExec(`UPDATE radio_origins SET expires_at=now()-interval '1 second' WHERE id=$1`, origin)
			} else if err := f.db.DisconnectRadio(ctx, origin); err != nil {
				t.Fatal(err)
			}
			next, err := f.db.ConnectRadio(ctx, "local", "fresh approval", time.Now().Add(time.Hour))
			if err != nil || next == origin {
				t.Fatalf("new origin: %s %v", next, err)
			}
			fresh := attach(next)
			if fresh == first {
				t.Fatal("revived retired offer")
			}
			f.request(f.other, path+"stream?sourceId="+first, nil, 404, nil)
			f.request(f.other, path+"stream?sourceId="+fresh, nil, 404, nil)
			if ids := offerSongs(t, f, pool, f.other, song); len(ids) != 1 || ids[0] != fresh {
				t.Fatalf("new offer: %v", ids)
			}
			f.request(f.other, path+"stream?sourceId="+fresh, nil, 200, nil)
			f.request(f.other, path+"save", catalog.Save{SourceID: first}, 404, nil)
			f.mustExec(`UPDATE radio_offers SET expires_at=now()-interval '1 day'`)
			f.mustExec(`UPDATE radio_media SET touched_at=now()-interval '8 days'`)
			if err := pool.Sweep(ctx); err != nil {
				t.Fatal(err)
			}
			f.count(`user_library WHERE user_id=$1 AND track_id=$2 AND catalog_source_id=$3`, 1, f.account, saved.TrackID, first)
			f.count(`track_favorites WHERE user_id=$1 AND track_id=$2`, 1, f.account, saved.TrackID)
			f.count(`catalog_grants WHERE track_id=$1 AND source_id=$2 AND revoked_at IS NOT NULL`, 1, saved.TrackID, first)
			store.Lock()
			defer store.Unlock()
			if len(store.data) != 1 || store.deletes != 1 {
				t.Fatal("cleanup did not preserve exactly the kept copy")
			}
		})
	}
}
