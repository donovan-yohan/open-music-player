package api

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"testing"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/download"
	"github.com/openmusicplayer/backend/internal/playlistimport"
	"github.com/openmusicplayer/backend/internal/playlistsync"
)

// Picking another upload for a song while its playlist is imported or synced.
// These run the real import service on PostgreSQL. Only the provider's answers
// are made up.

const importedList = "https://www.youtube.com/playlist?list=PLpicks"

const entryOne, entryTwo, entryThree = "AAAAAAAAAA1", "AAAAAAAAAA2", "AAAAAAAAAA3"

type pickFixture struct {
	*addFixture
	library *db.LibraryRepository
	imports *playlistimport.ImportRepository
}

func newPickFixture(t *testing.T) *pickFixture {
	f := newAddFixture(t)
	return &pickFixture{f, db.NewLibraryRepository(f.db), playlistimport.NewImportRepository(f.db)}
}

func (f *pickFixture) track(verified bool) (id int64) {
	f.t.Helper()
	if err := f.db.QueryRow(`INSERT INTO tracks(identity_hash, title, storage_key, mb_recording_id, mb_verified) VALUES ($1, 'upload', 'key', CASE WHEN $3 THEN $2::uuid END, $3) RETURNING id`,
		uuid.NewString(), popOff, verified).Scan(&id); err != nil {
		f.t.Fatal(err)
	}
	return id
}

func (f *pickFixture) save(id int64) {
	f.t.Helper()
	if _, err := f.library.AddTrackToLibrary(f.t.Context(), f.account, id); err != nil && !errors.Is(err, db.ErrTrackAlreadyInLibrary) {
		f.t.Fatal(err)
	}
}

func (f *pickFixture) tryPick(id int64) error {
	return f.library.SaveRecording(f.t.Context(), f.account, "", id, download.Recording{MBID: popOff, Title: "Pop Off Pop Off", Artist: "KiiiKiii", Chosen: download.ChosenListener})
}

func (f *pickFixture) pick(id int64) {
	f.t.Helper()
	if err := f.tryPick(id); err != nil {
		f.t.Fatal(err)
	}
}

func (f *pickFixture) name(track int64, body string) {
	f.t.Helper()
	if w := f.put(f.account, fmt.Sprintf("tracks/%d/metadata-override", track), body); w.Code != http.StatusOK {
		f.t.Fatalf("edit = %d %s", w.Code, w.Body)
	}
}

func (f *pickFixture) names(track int64) string {
	var title, artist string
	_ = f.db.QueryRow(`SELECT COALESCE(title,'-'), COALESCE(artist,'-') FROM track_metadata_overrides WHERE user_id=$1 AND track_id=$2`, f.account, track).Scan(&title, &artist)
	return title + "/" + artist
}

func (f *pickFixture) members(list int64) (ids, places, silent []int64) {
	f.t.Helper()
	if err := f.db.QueryRow(`SELECT COALESCE(array_agg(track_id ORDER BY position, track_id),'{}'), COALESCE(array_agg(position ORDER BY position, track_id),'{}'),
		COALESCE(array_agg(track_id) FILTER (WHERE NOT EXISTS (SELECT 1 FROM user_library l WHERE l.user_id=$2 AND l.track_id=t.track_id)),'{}')
		FROM playlist_tracks t WHERE playlist_id=$1`, list, f.account).Scan(pq.Array(&ids), pq.Array(&places), pq.Array(&silent)); err != nil {
		f.t.Fatal(err)
	}
	return
}

// Fails if a row of the playlist is refused by /playback/urls.
func (f *pickFixture) plays(list int64) []int64 {
	f.t.Helper()
	ids, places, silent := f.members(list)
	if len(ids) > 0 {
		if code := f.play(f.account, ids...); code != http.StatusOK || len(silent) > 0 {
			f.t.Errorf("playlist %v does not play: %d; not in the Library: %v", ids, code, silent)
		}
	}
	for i, p := range places {
		if int(p) != i {
			f.t.Errorf("positions = %v", places)
			break
		}
	}
	return ids
}

type listAdapter struct{ ids []string }

func (a *listAdapter) Resolve(context.Context, string) (playlistsync.Snapshot, error) {
	s := playlistsync.Snapshot{Complete: true, Source: playlistsync.Source{Provider: "youtube", PlaylistID: "PLpicks", CanonicalURL: importedList, Metadata: playlistsync.SourceMetadata{Title: "List"}}}
	for _, id := range a.ids {
		s.Entries = append(s.Entries, playlistsync.Entry{StableID: id, SourceURL: "https://www.youtube.com/watch?v=" + id, Metadata: playlistsync.EntryMetadata{Title: id, DurationMS: 1000}})
	}
	return s, nil
}

// FindTrackBySource with a fixed answer, and a hook to run something else at that moment.
type knownTracks struct {
	tracks map[string]int64
	before map[string]func()
}

func (s *knownTracks) FindTrackBySource(_ context.Context, _, id, _ string) (*db.Track, error) {
	if hook := s.before[id]; hook != nil {
		hook()
	}
	if track := s.tracks[id]; track != 0 {
		return &db.Track{ID: track}, nil
	}
	return nil, nil
}

type watchedSources struct {
	*db.PlaylistSourceRepository
	beforeLoad func()
}

func (s watchedSources) LoadBinding(ctx context.Context, user uuid.UUID, list int64) (*db.PlaylistSourceBinding, []db.PlaylistSourceEntry, error) {
	b, e, err := s.PlaylistSourceRepository.LoadBinding(ctx, user, list)
	if s.beforeLoad != nil {
		s.beforeLoad()
	}
	return b, e, err
}

func (f *pickFixture) service(adapter *listAdapter, tracks *knownTracks, beforeLoad func()) *playlistimport.Service {
	decisions := db.NewSourceSelectionRepository(f.db)
	return playlistimport.NewService(playlistimport.Config{Store: f.imports, Playlists: db.NewPlaylistRepository(f.db), Tracks: tracks, Library: f.library,
		SourceBindings: watchedSources{db.NewPlaylistSourceRepository(f.db), beforeLoad}, SourceAdapter: adapter, Selections: decisions, Ingestion: db.NewSourceSelectionIngestion(f.db, decisions)})
}

func (f *pickFixture) sync(service *playlistimport.Service, list int64) string {
	f.t.Helper()
	state, err := service.InspectSync(f.t.Context(), f.account, list)
	if err != nil {
		f.t.Fatal(err)
	}
	key := uuid.New()
	if _, err = service.StartSync(f.t.Context(), f.account, list, state.BindingID, key); err != nil {
		f.t.Fatal(err)
	}
	for range 3 {
		if _, err = service.ProcessNextSync(f.t.Context()); err != nil {
			f.t.Fatal(err)
		}
	}
	state, err = service.InspectSync(f.t.Context(), f.account, list, key)
	if err != nil {
		f.t.Fatal(err)
	}
	return state.Operation.Status
}

// The pick finishes while the import is still walking the rest of the list.
func TestAPickDuringAnImport(t *testing.T) {
	f := newPickFixture(t)
	old, next, other := f.track(false), f.track(false), f.track(false)
	f.pick(old)
	tracks := &knownTracks{tracks: map[string]int64{entryOne: old, entryTwo: other}, before: map[string]func(){entryTwo: func() { f.pick(next) }}}
	service := f.service(&listAdapter{ids: []string{entryOne, entryTwo}}, tracks, nil)
	result, err := service.StartImport(t.Context(), f.account, playlistimport.ImportRequest{URL: importedList})
	if err != nil {
		t.Fatalf("import: %v", err)
	}
	want := []int64{next, other}
	if got := f.plays(result.Job.PlaylistID); !slices.Equal(got, want) {
		t.Errorf("playlist = %v, want %v", got, want)
	}
	tracks.before = nil
	if status := f.sync(service, result.Job.PlaylistID); status != "complete" {
		t.Errorf("sync = %s", status)
	}
	if got := f.plays(result.Job.PlaylistID); !slices.Equal(got, want) {
		t.Errorf("playlist after a sync = %v, want %v", got, want)
	}
}

// The pick finishes between the saved mapping and the link of its items.
func TestAPickBeforeImportItemsAreLinked(t *testing.T) {
	f := newPickFixture(t)
	old, next, other := f.track(false), f.track(false), f.track(false)
	f.pick(old)
	service := f.service(&listAdapter{ids: []string{entryOne, entryTwo}}, &knownTracks{tracks: map[string]int64{entryOne: old, entryTwo: other}}, func() { f.pick(next) })
	if _, err := service.StartImport(t.Context(), f.account, playlistimport.ImportRequest{URL: importedList}); err != nil {
		t.Errorf("the import fails: %v", err)
	}
	var list int64
	var status string
	_ = f.db.QueryRow(`SELECT playlist_id, status FROM playlist_import_jobs`).Scan(&list, &status)
	if got := f.plays(list); status != "complete" || !slices.Equal(got, []int64{next, other}) {
		t.Errorf("import is %s with %v, want %v", status, got, []int64{next, other})
	}
}

// Sync now builds the links of an older import from the import's own items.
func TestAPickInAnOlderImportSurvivesSync(t *testing.T) {
	f := newPickFixture(t)
	other, old, next := f.track(false), f.track(false), f.track(false)
	f.save(other)
	f.pick(old)
	list := f.playlist(other, old)
	job := uuid.NewString()
	f.mustExec(`INSERT INTO playlist_import_jobs(id,user_id,playlist_id,source_url,status,max_items) VALUES ($1,$2,$3,$4,'complete',10)`, job, f.account, list, importedList)
	f.mustExec(`INSERT INTO playlist_import_items(import_job_id,source_index,playlist_position,source_id,source_url,title,status,track_id)
		VALUES ($1,1,0,$2,'https://www.youtube.com/watch?v='||$2,'a','imported',$3),($1,2,1,$4,'https://www.youtube.com/watch?v='||$4,'b','imported',$5)`, job, entryOne, other, entryTwo, old)
	f.pick(next)
	if got := f.plays(list); !slices.Equal(got, []int64{other, next}) {
		t.Errorf("after the pick = %v", got)
	}
	service := f.service(&listAdapter{ids: []string{entryOne, entryTwo}}, &knownTracks{}, nil)
	if status := f.sync(service, list); status != "complete" {
		t.Errorf("sync = %s", status)
	}
	if got := f.plays(list); !slices.Equal(got, []int64{other, next}) {
		t.Errorf("after Sync now = %v, want %v", got, []int64{other, next})
	}
}

func (f *pickFixture) linked(tracks ...int64) (list int64, service *playlistimport.Service, adapter *listAdapter, items []int64) {
	f.t.Helper()
	known := map[string]int64{}
	adapter = &listAdapter{}
	for i, id := range tracks {
		entry := fmt.Sprintf("AAAAAAAAAA%d", i+1)
		adapter.ids, known[entry] = append(adapter.ids, entry), id
	}
	service = f.service(adapter, &knownTracks{tracks: known}, nil)
	result, err := service.StartImport(f.t.Context(), f.account, playlistimport.ImportRequest{URL: importedList})
	if err != nil {
		f.t.Fatal(err)
	}
	for _, item := range result.Items {
		items = append(items, item.ID)
	}
	return result.Job.PlaylistID, service, adapter, items
}

// A worker can repeat a finished item after a restart. It adds to the Library first.
func TestAPickSurvivesARepeatedImportItem(t *testing.T) {
	f := newPickFixture(t)
	old, next, other := f.track(false), f.track(false), f.track(false)
	f.pick(old)
	list, _, _, items := f.linked(old, other)
	f.pick(next)
	f.save(old)
	if err := f.imports.CompletePlaylistImportItem(t.Context(), items[0], old); err != nil {
		t.Errorf("a finished item fails when repeated: %v", err)
	}
	if got := f.plays(list); !slices.Equal(got, []int64{next, other}) {
		t.Errorf("playlist = %v, want %v", got, []int64{next, other})
	}
}

// Picks, syncs, repeated completions and reorders at once.
func TestPicksSyncsAndReordersTogether(t *testing.T) {
	f := newPickFixture(t)
	a, b, other, third := f.track(false), f.track(false), f.track(false), f.track(false)
	f.pick(a)
	f.save(third)
	list, service, adapter, items := f.linked(a, other, third)
	own := f.playlist(other, a, third)
	lists := db.NewPlaylistRepository(f.db)
	errs, silent := map[string]int{}, 0
	current, spare := a, b
	for round := range 20 {
		var wg sync.WaitGroup
		var mu sync.Mutex
		start := make(chan struct{})
		run := func(what string, work func() error) {
			wg.Add(1)
			go func() {
				defer wg.Done()
				<-start
				if err := work(); err != nil {
					mu.Lock()
					errs[what+": "+err.Error()]++
					mu.Unlock()
				}
			}()
		}
		run("pick", func() error { return f.tryPick(spare) })
		run("repeat", func() error { return f.imports.CompletePlaylistImportItem(t.Context(), items[0], current) })
		run("repeat-other", func() error { return f.imports.CompletePlaylistImportItem(t.Context(), items[1], other) })
		run("reorder", func() error { return lists.ReorderTrack(t.Context(), own, third, round%3) })
		run("order-source", func() error { return lists.ReorderTrack(t.Context(), list, third, round%3) })
		adapter.ids = []string{entryOne, entryTwo, entryThree}
		if round%2 == 0 {
			adapter.ids = []string{entryThree, entryOne, entryTwo}
		}
		run("sync", func() error {
			state, err := service.InspectSync(t.Context(), f.account, list)
			if err != nil {
				return err
			}
			if _, err := service.StartSync(t.Context(), f.account, list, state.BindingID, uuid.New()); err != nil {
				return err
			}
			for range 2 {
				if _, err := service.ProcessNextSync(t.Context()); err != nil {
					return err
				}
			}
			return nil
		})
		close(start)
		wg.Wait()
		for _, id := range []int64{list, own} {
			ids, places, gone := f.members(id)
			if len(gone) > 0 || len(ids) != 3 {
				silent++
				t.Logf("round %d list %d: %v at %v, not in the Library %v (pick %d)", round, id, ids, places, gone, spare)
			}
			for i, p := range places {
				if int(p) != i {
					t.Errorf("round %d positions %v", round, places)
				}
			}
		}
		if got := f.owned(f.account); got != spare {
			t.Fatalf("round %d: the song is %d, want %d", round, got, spare)
		}
		current, spare = spare, current
	}
	t.Logf("errors: %v", errs)
	if silent > 0 {
		t.Errorf("%d playlists with a silent or missing row", silent)
	}
	for what := range errs {
		if strings.Contains(what, "deadlock") {
			t.Errorf("%s", what)
		}
	}
	var status int
	_ = f.db.QueryRow(`SELECT count(*) FROM playlist_import_jobs WHERE is_source_sync AND status NOT IN ('complete','superseded')`).Scan(&status)
	t.Logf("syncs that did not end well: %d", status)
}

func (f *pickFixture) mix(track int64) (int, string) {
	r := httptest.NewRequest(http.MethodPost, "/api/v1/mix-plans", strings.NewReader(fmt.Sprintf(
		`{"schemaVersion":1,"name":"Mine","clips":[{"clipId":"c","queueItemId":"q","trackId":%d,"sourceStartMs":0,"sourceEndMs":60000,"timelineStartMs":0,"gainDb":0}]}`, track)))
	w := httptest.NewRecorder()
	NewMixPlanHandlers(db.NewMixPlanRepository(f.db)).CreateMixPlan(w, r.WithContext(context.WithValue(r.Context(), auth.UserContextKey, &auth.UserContext{UserID: f.account})))
	return w.Code, w.Body.String()
}

// A kept copy stays in the Library. What the listener does to it afterwards is theirs.
func TestACopyKeptForAMixKeepsItsEdits(t *testing.T) {
	for _, verified := range []bool{false, true} {
		t.Run(fmt.Sprintf("verified=%t", verified), func(t *testing.T) {
			f := newPickFixture(t)
			kept, next, third := f.track(verified), f.track(false), f.track(false)
			f.save(kept)
			if !verified {
				f.pick(kept)
			}
			if code, body := f.mix(kept); code != http.StatusCreated {
				t.Fatal(code, body)
			}
			f.pick(next)
			f.name(kept, `{"title":"Cut for my mix","artist":null,"album":null}`)
			if err := f.library.AddFavorite(t.Context(), f.account, kept); err != nil {
				t.Fatal(err)
			}
			list := f.playlist(kept, next)
			f.pick(third)
			if got := f.names(kept); got != "Cut for my mix/-" {
				t.Errorf("the kept copy's names = %q, the new pick's = %q", got, f.names(third))
			}
			var liked bool
			_ = f.db.QueryRow(`SELECT EXISTS (SELECT 1 FROM track_favorites WHERE user_id=$1 AND track_id=$2)`, f.account, kept).Scan(&liked)
			if !liked {
				t.Error("the kept copy lost its like")
			}
			if got := f.plays(list); !slices.Equal(got, []int64{kept, third}) {
				t.Errorf("playlist = %v, want %v", got, []int64{kept, third})
			}
		})
	}
}

// Each name the listener typed on either copy stays. Where both have one, the new copy's wins.
func TestAPickKeepsNamesFromBothCopies(t *testing.T) {
	f := newPickFixture(t)
	old, next := f.track(false), f.track(false)
	f.pick(old)
	f.save(next)
	f.name(old, `{"title":"Old Title","artist":"Old Artist","album":null}`)
	f.name(next, `{"title":null,"artist":"New Artist","album":null}`)
	f.pick(next)
	if got := f.names(next); got != "Old Title/New Artist" {
		t.Errorf("names = %q", got)
	}
}
