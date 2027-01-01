package api

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/storage"
)

// The store checks the same create-only boundary as production. All media
// in these journeys is synthetic; no test contacts an outside provider.
type householdStore struct {
	sync.Mutex
	data          map[string][]byte
	puts, deletes int
}

func (s *householdStore) PutCatalogObject(_ context.Context, k string, data []byte) error {
	s.Lock()
	defer s.Unlock()
	if !storage.IsCatalogKey(k) || s.data[k] != nil {
		return fmt.Errorf("not a new key")
	}
	s.puts++
	s.data[k] = bytes.Clone(data)
	return nil
}
func (s *householdStore) GetObject(_ context.Context, k string) (io.ReadCloser, *storage.ObjectInfo, error) {
	s.Lock()
	defer s.Unlock()
	d := s.data[k]
	if d == nil {
		return nil, nil, io.EOF
	}
	return io.NopCloser(bytes.NewReader(d)), &storage.ObjectInfo{Size: int64(len(d)), ContentType: "audio/mpeg"}, nil
}
func (s *householdStore) DeleteObject(_ context.Context, k string) error {
	s.Lock()
	defer s.Unlock()
	s.deletes++
	delete(s.data, k)
	return nil
}
func (s *householdStore) StatObject(_ context.Context, key string) (*storage.ObjectInfo, error) {
	s.Lock()
	defer s.Unlock()
	return &storage.ObjectInfo{Size: int64(len(s.data[key]))}, nil
}

func householdIndex(t *testing.T, songs []catalog.Record) *metadataindex.Index {
	t.Helper()
	p := filepath.Join(t.TempDir(), "index.sqlite")
	artist := catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, MBID: songs[0].ArtistMBIDs[0], Title: songs[0].Artist}}
	if _, err := metadataindex.Build(t.Context(), p, bytes.NewReader(catalogtest.Feed(0, 1, append([]catalog.Record{artist}, songs...)...))); err != nil {
		t.Fatal(err)
	}
	idx, err := metadataindex.Open(t.Context(), p)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { idx.Close() })
	return idx
}

func TestHouseholdRadioConnectedWithoutIndex(t *testing.T) {
	f, store, pool, origin := radioFixturePool(t, "local", nil)
	artist := uuid.NewString()
	song := catalogSong(artist, "Household signal")
	seed := f.owned(catalogSong(artist, "Seed"))
	f.mustExec(`UPDATE tracks SET artist=$1,mb_artist_id=$2 WHERE id=$3`, song.Artist, artist, seed)
	data := catalogtest.Silence(36)
	id, err := pool.AttachRadio(t.Context(), origin, song.MBID, artist, song.Title, song.Artist, fmt.Sprintf("sha256:%x", sha256.Sum256(data)), data)
	if err != nil {
		t.Fatal(err)
	}
	srv := newRadioWireServer(t, NewRadioHandlers(db.NewLibraryRepository(f.db).WithRadioPool(pool), store), nil)
	body := fmt.Sprintf(`{"context":"song","seedTrackIds":[%d],"mode":"playlist","sources":"catalog"}`, seed)
	for _, user := range []uuid.UUID{f.other, f.account} {
		status, _, raw := radioWirePost(t, srv, radioRecommendationsPath, signNearbyTestToken(t, user, radioFixtureSecret), body)
		var got struct {
			Rows []contextChoice `json:"recommendations"`
		}
		if status != 200 || json.Unmarshal([]byte(raw), &got) != nil || got.Rows == nil {
			t.Fatalf("status %d: %.180s", status, raw)
		}
		if user == f.other {
			if len(got.Rows) != 0 {
				t.Fatal("another account's Library supplied a seed")
			}
			continue
		}
		if len(got.Rows) != 1 || got.Rows[0].Recording == nil || got.Rows[0].Recording.SourceID != id || got.Rows[0].Recording.MBID != song.MBID {
			t.Fatalf("not playable: %s", raw)
		}
	}
	stream := "recordings/" + song.MBID + "/stream?sourceId=" + id
	f.request(f.other, stream, nil, 404, nil)
	if !bytes.Equal(f.request(f.account, stream, nil, 200, nil).Body.Bytes(), data) {
		t.Fatal("wrong recording")
	}
	f.count("user_library", 1)
}

func TestHouseholdRadioFromUnpublishedIndex(t *testing.T) {
	artist := uuid.NewString()
	song := catalogSong(artist, "Unheard")
	idx := householdIndex(t, []catalog.Record{song})
	f := newCatalogFixture(t, CatalogOptions{MetadataIndex: idx})
	seed := f.owned(catalogSong(artist, "Now playing"))
	f.mustExec(`UPDATE tracks SET artist=$1,mb_artist_id=$2 WHERE id=$3`, song.Artist, artist, seed)
	f.mustExec(`INSERT INTO user_library(user_id,track_id) VALUES ($1,$2)`, f.other, seed)
	f.mustExec(`INSERT INTO radio_origins(provider,rights_ref,expires_at) VALUES ('youtube','generated silence',now()+interval '1 month')`)
	store := &householdStore{data: map[string][]byte{}}
	raw := catalogtest.Silence(36)
	var pulls atomic.Int32
	held := make(chan struct{})
	started := make(chan struct{}, 2)
	const url = "https://www.youtube.com/watch?v=ABCDEFGHIJK"
	lookup := func(ctx context.Context, r catalog.Record) ([]catalog.Source, bool) {
		l, ok := catalog.Link(r.MBID, url, true)
		if !ok || r.MBID != song.MBID {
			return nil, false
		}
		return []catalog.Source{l}, false
	}
	capture := func(ctx context.Context, key string) ([]byte, error) {
		if key != url {
			return nil, fmt.Errorf("unexpected source")
		}
		pulls.Add(1)
		started <- struct{}{}
		select {
		case <-held:
			return raw, nil
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	pool := db.NewRadioPool(f.db, idx, store, lookup, fixtureAcquirer(f, store, capture))
	stop := pool.Start(t.Context())
	defer stop()
	f.router.catalog.Pool = pool
	f.router.catalog.Objects = store
	srv := newRadioWireServer(t, NewRadioHandlers(db.NewLibraryRepository(f.db).WithRadioPool(pool), store), nil)
	get := func(user uuid.UUID, sources string) []contextChoice {
		body := fmt.Sprintf(`{"context":"song","seedTrackIds":[%d],"mode":"playlist","sources":%q}`, seed, sources)
		status, _, raw := radioWirePost(t, srv, radioRecommendationsPath, signNearbyTestToken(t, user, radioFixtureSecret), body)
		var out struct {
			Rows []contextChoice `json:"recommendations"`
		}
		if status != 200 || json.Unmarshal([]byte(raw), &out) != nil || out.Rows == nil {
			t.Fatalf("radio status %d: %.240s", status, raw)
		}
		return out.Rows
	}
	if len(get(f.account, "library")) != 0 || pulls.Load() != 0 {
		t.Fatal("saved-only playback requested new audio")
	}
	a := get(f.account, "catalog")
	if len(a) != 1 || a[0].Recording == nil || a[0].Recording.MBID != song.MBID || !a[0].Recording.CanSave {
		t.Fatalf("first page: %+v", a)
	}
	select {
	case <-started:
	case <-time.After(4 * time.Second):
		t.Fatal("lookahead did not start while current song was playing")
	}
	id := a[0].Recording.SourceID
	prefix := "recordings/" + song.MBID
	stream := prefix + "/stream?sourceId=" + id
	f.request(f.other, stream, nil, 404, nil)
	b := get(f.other, "all")
	if len(b) != 1 || b[0].Recording == nil || b[0].Recording.SourceID != id {
		t.Fatalf("second listener did not join: %+v", b)
	}
	f.count(`tracks`, 1)
	f.count(`user_library`, 2)
	f.count(`radio_media`, 1)
	f.count(`catalog_grants`, 0)
	close(held)
	for _, u := range []uuid.UUID{f.account, f.other} {
		w := f.request(u, stream, nil, 200, nil)
		if !bytes.Equal(w.Body.Bytes(), raw) || w.Header().Get("X-SoundQ-Source-Id") != id {
			t.Fatal("wrong copy or truncated playback")
		}
		var check catalog.Sources
		f.request(u, prefix+"/sources", nil, 200, &check)
		if len(check.Sources) != 1 || check.Sources[0].SourceID != id || check.Sources[0].Match != "authorized" || !check.Sources[0].CanSave || check.Recording.TrackID != 0 {
			t.Fatalf("client recheck: %+v", check)
		}
	}
	f.count(`tracks`, 1)
	f.count(`user_library`, 2)
	f.count(`catalog_publication`, 0)
	f.count(`catalog_entries`, 0)
	choice := catalog.Save{SourceID: id}
	var first, second catalog.Receipt
	f.request(f.account, prefix+"/save", choice, 200, &first)
	if !first.Saved || first.TrackID <= 0 {
		t.Fatalf("first Keep: %+v", first)
	}
	f.count(`user_library WHERE track_id=$1 AND user_id=$2`, 0, first.TrackID, f.other)
	if len(get(f.account, "catalog")) != 0 {
		t.Fatal("saved song still offered as unsaved")
	}
	like := map[string]any{"sourceId": id, "like": true}
	for _, invalid := range []any{false, nil, "true", 1} {
		f.request(f.other, prefix+"/save", map[string]any{"sourceId": id, "like": invalid}, 400, nil)
	}
	f.request(f.other, prefix+"/save", map[string]any{"sourceId": id, "like": true, "playlistId": 1}, 400, nil)
	f.count(`track_favorites`, 0)
	f.request(f.other, prefix+"/save", like, 200, &second)
	if !second.Saved || second.TrackID != first.TrackID {
		t.Fatalf("second Keep: %+v", second)
	}
	var repeat map[string]any
	f.request(f.other, prefix+"/save", like, 200, &repeat)
	if repeat["liked"] != true || repeat["saved"] != false {
		t.Fatalf("idempotent Like: %+v", repeat)
	}
	f.count(`track_favorites WHERE user_id=$1 AND track_id=$2`, 1, f.other, first.TrackID)
	f.count(`track_favorites WHERE user_id=$1`, 0, f.account)
	f.count(`tracks`, 2)
	f.count(`user_library`, 4)
	f.mustExec(`UPDATE radio_media SET touched_at=now()-interval '10 days'`)
	f.mustExec(`UPDATE radio_offers SET expires_at=now()-interval '9 days'`)
	if err := pool.Sweep(t.Context()); err != nil {
		t.Fatal(err)
	}
	f.count(`catalog_grants WHERE track_id=$1`, 1, first.TrackID)
	store.Lock()
	defer store.Unlock()
	if pulls.Load() != 1 || store.puts != 1 || store.deletes != 0 {
		t.Fatalf("pulls=%d writes=%d deletes=%d", pulls.Load(), store.puts, store.deletes)
	}
}
