package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
	"github.com/openmusicplayer/backend/internal/db"
)

func TestHouseholdRadioFindMoreFollowsOnlyThisOffer(t *testing.T) {
	f, _, pool, _ := radioFixturePool(t, "soundcloud", func(context.Context, string) ([]byte, error) {
		return catalogtest.Silence(36), nil
	})
	song := catalogSong(uuid.NewString(), "offered")
	id := offerSongs(t, f, pool, f.account, song)[0]
	stop := pool.Start(t.Context())
	defer stop()
	path := "recordings/" + song.MBID + "/"
	f.request(f.account, path+"stream?sourceId="+id, nil, 200, nil)
	link, ok := catalog.Link(song.MBID, "https://soundcloud.com/fixture/alternative", false)
	if !ok {
		t.Fatal("invalid alternate")
	}
	calls := 0
	f.router.catalog.Lookup = func(_ context.Context, rec catalog.Record) ([]catalog.Source, bool) {
		if rec.MBID != song.MBID || rec.Title != song.Title {
			t.Fatal("wrong recording supplied to lookup")
		}
		calls++
		if calls == 3 {
			f.mustExec(`UPDATE radio_offers SET expires_at=now() WHERE user_id=$1`, f.account)
		}
		return []catalog.Source{link}, false
	}
	lookup := path + "sources?lookup=providers"
	f.request(f.other, lookup, nil, 404, nil)
	f.request(f.account, path+"sources", nil, 200, nil)
	if calls != 0 {
		t.Fatal("a plain read or another listener triggered lookup")
	}
	var reply catalog.Sources
	f.request(f.account, lookup, nil, 200, &reply)
	if calls != 1 || reply.Recording.SourceID != id || len(reply.Sources) != 2 || reply.Sources[0].SourceID != link.SourceID || reply.Sources[0].CanSave {
		t.Fatalf("lookup must preserve the grant without authorizing alternatives: %+v", reply)
	}
	f.request(f.account, path+"reject", map[string]string{"sourceId": uuid.NewString()}, 409, nil)
	f.request(f.account, path+"reject", map[string]string{"sourceId": link.SourceID}, 200, nil)
	var filtered catalog.Sources
	f.request(f.account, lookup, nil, 200, &filtered)
	if len(filtered.Sources) != 1 || filtered.Sources[0].SourceID != id || len(filtered.HiddenSources) != 1 || filtered.HiddenSources[0].SourceID != link.SourceID {
		t.Fatalf("wrong source hidden: %+v", filtered)
	}
	f.request(f.account, lookup, nil, 404, nil)
	f.request(f.account, lookup, nil, 404, nil)
	if calls != 3 {
		t.Fatalf("expired offer reached lookup: %d calls", calls)
	}
}

func TestHouseholdRadioPlaylistAfterKeepAndDisconnect(t *testing.T) {
	f, _, pool, origin := radioFixturePool(t, "soundcloud", func(context.Context, string) ([]byte, error) {
		return catalogtest.Silence(36), nil
	})
	song := catalogSong(uuid.NewString(), "kept")
	id := offerSongs(t, f, pool, f.account, song)[0]
	stop := pool.Start(t.Context())
	defer stop()
	save := "recordings/" + song.MBID + "/save"
	var kept, result catalog.Receipt
	f.request(f.account, save, catalog.Save{SourceID: id}, 200, &kept)
	if err := f.db.DisconnectRadio(t.Context(), origin); err != nil {
		t.Fatal(err)
	}
	choice := catalog.Save{TrackID: kept.TrackID, PlaylistID: f.playlist()}
	f.request(f.other, save, choice, 404, nil)
	f.request(f.account, "recordings/"+uuid.NewString()+"/save", choice, 404, nil)
	f.request(f.account, save, choice, 200, &result)
	if !result.Added || result.TrackID != kept.TrackID || result.PlaylistID != choice.PlaylistID {
		t.Fatalf("wrong copy added: %+v", result)
	}
	f.request(f.account, save, choice, 200, &result)
	f.count(`playlist_tracks WHERE playlist_id=$1 AND track_id=$2`, 1, choice.PlaylistID, kept.TrackID)
}

func TestHouseholdRadioOfferedContinuation(t *testing.T) {
	for _, mode := range []string{"playlist", "mix"} {
		t.Run(mode, func(t *testing.T) {
			f, store, _, _ := radioFixturePool(t, "soundcloud", nil)
			artist := uuid.NewString()
			seed, next := catalogSong(artist, "seed"), catalogSong(artist, "second")
			idx := householdIndex(t, []catalog.Record{seed, next})
			pool := db.NewRadioPool(f.db, idx, store, nil, nil)
			offerSongs(t, f, pool, f.account, seed)
			if mode == "playlist" {
				f.mustExec(`INSERT INTO catalog_source_rejections(user_id,recording_id,source_id,label) VALUES($1,$2,$3,'retired copy')`, f.account, next.MBID, uuid.NewString())
			} else {
				f.mustExec(`INSERT INTO mb_acousticbrainz(recording_mbid,bpm,camelot) VALUES($1,120,'6A'),($2,123,'6A')`, seed.MBID, next.MBID)
			}
			srv := newRadioWireServer(t, NewRadioHandlers(db.NewLibraryRepository(f.db).WithRadioPool(pool), store), nil)
			body := fmt.Sprintf(`{"context":"song","seedMbid":%q,"mode":%q,"sources":"catalog"}`, seed.MBID, mode)
			read := func(user uuid.UUID) []contextChoice {
				t.Helper()
				status, _, raw := radioWirePost(t, srv, radioRecommendationsPath, signNearbyTestToken(t, user, radioFixtureSecret), body)
				var out struct {
					Rows []contextChoice `json:"recommendations"`
				}
				if status != 200 || json.Unmarshal([]byte(raw), &out) != nil || out.Rows == nil {
					t.Fatalf("radio status %d: %.240s", status, raw)
				}
				return out.Rows
			}
			if len(read(f.other)) != 0 {
				t.Fatal("another listener could use the offer as a seed")
			}
			rows := read(f.account)
			if len(rows) != 1 || rows[0].Recording == nil || rows[0].Recording.MBID != next.MBID || mode == "mix" && rows[0].BPM != 123 {
				t.Fatalf("lost the next compatible recording: %+v", rows)
			}
			f.mustExec(`INSERT INTO catalog_source_rejections(user_id,recording_id,source_id,label) VALUES($1,$2,$3,'current copy')`, f.account, next.MBID, rows[0].Recording.SourceID)
			if len(read(f.account)) != 0 {
				t.Fatal("rejected current copy offered again")
			}
		})
	}
}

func TestHouseholdRadioSkipUsesCommittedSuccessor(t *testing.T) {
	f, _, pool, _ := radioFixturePool(t, "soundcloud", nil)
	artist := uuid.NewString()
	first := catalogSong(artist, "one")
	ids := offerSongs(t, f, pool, f.account, first, catalogSong(artist, "two"), catalogSong(artist, "three"))
	f.mustExec(`UPDATE radio_media SET priority=0`)
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	tx, err := f.db.BeginTx(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	var pid int
	if _, err = tx.ExecContext(ctx, `SELECT pg_advisory_xact_lock(hashtextextended('soundq:radio:admit',0))`); err != nil {
		t.Fatal(err)
	}
	if err = tx.QueryRowContext(ctx, `SELECT pg_backend_pid()`).Scan(&pid); err != nil {
		t.Fatal(err)
	}
	if _, err = tx.ExecContext(ctx, `UPDATE radio_offers SET successor=$3 WHERE user_id=$1 AND source_id=$2`, f.account, ids[0], ids[2]); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- pool.Await(ctx, f.account, first.MBID, ids[0]) }()
	f.blocked(ctx, pid)
	if err = tx.Commit(); err != nil {
		t.Fatal(err)
	}
	// A separate writer can expire the offer once the skip promotion commits.
	var expired bool
	for !expired {
		err = f.db.QueryRowContext(ctx, `WITH expired AS (UPDATE radio_offers o SET expires_at=now() FROM radio_media m WHERE m.source_id=o.source_id AND m.priority=3 RETURNING 1) SELECT EXISTS(SELECT 1 FROM expired)`).Scan(&expired)
		if err != nil {
			t.Fatal(err)
		}
		if !expired {
			time.Sleep(10 * time.Millisecond)
		}
	}
	if err = <-done; !errors.Is(err, catalog.ErrNotFound) {
		t.Fatalf("lost cancellation while waiting: %v", err)
	}
	f.count(`radio_media WHERE source_id=$1 AND priority=2`, 1, ids[2])
	f.count(`radio_media WHERE source_id=$1 AND priority=0`, 1, ids[1])
}
