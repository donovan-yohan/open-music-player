package playlistimport

import (
	"bytes"
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
	"fmt"
	"log"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/download"
	"github.com/openmusicplayer/backend/internal/playlistsync"
)

func TestStartImportReusesExistingTracksQueuesNewTracksAndPreservesSourceOrder(t *testing.T) {
	ctx := context.Background()
	userID := uuid.MustParse("11111111-1111-1111-1111-111111111111")
	store := newFakeStore()
	playlists := &fakePlaylists{}
	tracks := &fakeTrackSources{bySourceID: map[string]*db.Track{"known": {ID: 42, Title: "Known"}}}
	library := &fakeLibrary{}
	downloader := &fakeDownloader{}
	selections := &fakeSourceSelections{}
	ingestion := &fakeTrustedIngestion{}
	enumerator := &fakeEnumerator{entries: []Entry{
		{SourceID: "known", SourceURL: "https://www.youtube.com/watch?v=known", Title: "Known"},
		{SourceID: "new", SourceURL: "https://www.youtube.com/watch?v=new", Title: "New"},
		{SourceID: "gone", SourceURL: "https://www.youtube.com/watch?v=gone", Title: "Gone", Unavailable: true, Error: "private video"},
	}}
	service := NewService(Config{Store: store, Playlists: playlists, Tracks: tracks, Library: library, Downloader: downloader, Selections: selections, Ingestion: ingestion, Enumerator: enumerator, MaxItems: 10})

	result, err := service.StartImport(ctx, userID, ImportRequest{URL: "https://music.youtube.com/playlist?list=PLfixture", Name: "mix"})
	if err != nil {
		t.Fatalf("StartImport returned error: %v", err)
	}

	if result.Job.PlaylistID != 1001 {
		t.Fatalf("PlaylistID = %d, want created playlist 1001", result.Job.PlaylistID)
	}
	if result.Job.TotalItems != 3 || result.Job.ImportedItems != 1 || result.Job.QueuedItems != 1 || result.Job.FailedItems != 1 || result.Job.Status != JobStatusImporting {
		t.Fatalf("unexpected job counts/status: %+v", result.Job)
	}
	if len(playlists.added) != 1 || playlists.added[0].trackID != 42 || playlists.added[0].position != 0 {
		t.Fatalf("existing track was not inserted at source position 0: %+v", playlists.added)
	}
	if got := library.added[42]; got != userID {
		t.Fatalf("existing track was not added/reused in user library; got %s", got)
	}
	if len(downloader.jobs) != 1 {
		t.Fatalf("queued downloads = %d, want 1", len(downloader.jobs))
	}
	job := downloader.jobs[0]
	if job.SourceID != "new" || job.PlaylistImportJobID != result.Job.ID.String() || job.PlaylistID != 1001 || job.PlaylistPosition != 1 {
		t.Fatalf("queued job missing playlist import metadata: %+v", job)
	}
	itemsBySource := map[string]ImportItem{}
	for _, item := range result.Items {
		itemsBySource[item.SourceID] = item
	}
	if itemsBySource["known"].Status != ItemStatusImported || !itemsBySource["known"].TrackID.Valid || itemsBySource["known"].TrackID.Int64 != 42 {
		t.Fatalf("known item not imported/reused: %+v", itemsBySource["known"])
	}
	if itemsBySource["new"].Status != ItemStatusQueued || !itemsBySource["new"].DownloadJobID.Valid {
		t.Fatalf("new item not queued: %+v", itemsBySource["new"])
	}
	if itemsBySource["gone"].Status != ItemStatusFailed || itemsBySource["gone"].Error.String != "private video" {
		t.Fatalf("unavailable item not tracked as failed: %+v", itemsBySource["gone"])
	}
	if len(selections.created) != 2 || len(selections.attachedTracks) != 1 || len(ingestion.persisted) != 1 {
		t.Fatalf("trusted decisions/persistence = %d/%d/%d, want 2/1/1", len(selections.created), len(selections.attachedTracks), len(ingestion.persisted))
	}
}

func TestStartImportResolvedSnapshotPersistsDisabledBindingAndMappings(t *testing.T) {
	userID := uuid.MustParse("11111111-1111-1111-1111-111111111111")
	snapshot := playlistsync.Snapshot{
		Source: playlistsync.Source{
			Provider:     "youtube",
			PlaylistID:   "PLresolved",
			CanonicalURL: "https://www.youtube.com/playlist?list=PLresolved",
			Metadata:     playlistsync.SourceMetadata{Title: "Resolved fixture"},
		},
		Complete: true,
		Entries: []playlistsync.Entry{
			{StableID: "known", SourceURL: "https://www.youtube.com/watch?v=known", Metadata: playlistsync.EntryMetadata{Title: "Known"}},
			{StableID: "new", SourceURL: "https://www.youtube.com/watch?v=new", Metadata: playlistsync.EntryMetadata{Title: "New"}},
			{StableID: "missing", SourceURL: "https://www.youtube.com/watch?v=missing", Metadata: playlistsync.EntryMetadata{Unavailable: true, Error: "private video"}},
			{StableID: "known", SourceURL: "https://www.youtube.com/watch?v=known", Metadata: playlistsync.EntryMetadata{Title: "Duplicate known"}},
		},
	}
	store := newFakeStore()
	bindingStore := &fakeSourceBindingStore{}
	adapter := &fakeSourceAdapter{snapshot: snapshot}
	enumerator := &fakeEnumerator{}
	service := NewService(Config{
		Store:          store,
		Playlists:      &fakePlaylists{},
		Tracks:         &fakeTrackSources{bySourceID: map[string]*db.Track{"known": {ID: 42, Title: "Known"}}},
		Library:        &fakeLibrary{},
		Downloader:     &fakeDownloader{},
		Selections:     &fakeSourceSelections{},
		Ingestion:      &fakeTrustedIngestion{},
		Enumerator:     enumerator,
		SourceAdapter:  adapter,
		SourceBindings: bindingStore,
	})

	result, err := service.StartImport(context.Background(), userID, ImportRequest{URL: "https://music.youtube.com/playlist?list=PLresolved"})
	if err != nil {
		t.Fatalf("StartImport returned error: %v", err)
	}
	if adapter.calls != 1 || enumerator.calls != 0 {
		t.Fatalf("resolution calls = adapter %d, enumerator %d; want one adapter call and no enumeration", adapter.calls, enumerator.calls)
	}
	if bindingStore.calls != 1 {
		t.Fatalf("ApplyResolvedMapping calls = %d, want 1", bindingStore.calls)
	}
	if store.associateItemsCalls != 1 || store.associatedItemCount != 4 {
		t.Fatalf("batch associations = %d calls for %d items, want 1 call for 4 items", store.associateItemsCalls, store.associatedItemCount)
	}
	binding := bindingStore.binding
	if binding == nil || binding.SyncEnabled || binding.Provider != "youtube" || binding.ProviderPlaylistID != "PLresolved" || binding.CanonicalURL != snapshot.Source.CanonicalURL {
		t.Fatalf("binding = %+v, want disabled resolved source binding", binding)
	}
	if !binding.SnapshotFingerprint.Valid || binding.SnapshotFingerprint.String == "" || binding.SnapshotFingerprint.String != snapshotFingerprint(snapshot) {
		t.Fatalf("snapshot fingerprint = %+v, want deterministic non-empty fingerprint", binding.SnapshotFingerprint)
	}
	if got := bindingStore.entries; len(got) != 3 {
		t.Fatalf("resolved mappings = %#v, want three unique provider entries", got)
	} else {
		wantIDs := []string{"known", "new", "missing"}
		wantTracks := []int64{42, 0, 0}
		for index, entry := range got {
			if entry.ProviderEntryID != wantIDs[index] || entry.SourceOrder != index || entry.TrackID != wantTracks[index] {
				t.Fatalf("mapping %d = %+v, want provider ID %q, order %d, track %d", index, entry, wantIDs[index], index, wantTracks[index])
			}
		}
	}
	if result.Job == nil || result.Job.PlaylistID != 1001 {
		t.Fatalf("result job = %+v, want imported playlist job", result.Job)
	}
	itemsBySource := make(map[string]ImportItem, len(result.Items))
	var firstKnown, duplicateKnown ImportItem
	for _, item := range result.Items {
		itemsBySource[item.SourceID] = item
		if item.SourceIndex == 1 {
			firstKnown = item
		}
		if item.SourceIndex == 4 {
			duplicateKnown = item
		}
	}
	for _, sourceID := range []string{"known", "new", "missing"} {
		item := itemsBySource[sourceID]
		if !item.PlaylistSourceEntryID.Valid || item.PlaylistSourceEntryID.Int64 <= 0 {
			t.Fatalf("item %q source entry ID = %+v, want associated source entry", sourceID, item.PlaylistSourceEntryID)
		}
	}
	if firstKnown.PlaylistSourceEntryID.Int64 != 1 || duplicateKnown.PlaylistSourceEntryID.Int64 != 1 {
		t.Fatalf("duplicate source entry IDs = %d/%d, want both first source entry ID 1", firstKnown.PlaylistSourceEntryID.Int64, duplicateKnown.PlaylistSourceEntryID.Int64)
	}
}

func TestStartImportResolvedSnapshotFailurePersistsNothing(t *testing.T) {
	tests := []struct {
		name     string
		adapter  *fakeSourceAdapter
		wantText string
	}{
		{name: "adapter error", adapter: &fakeSourceAdapter{err: errors.New("provider unavailable")}, wantText: "resolve playlist source"},
		{name: "incomplete snapshot", adapter: &fakeSourceAdapter{snapshot: playlistsync.Snapshot{Complete: false}}, wantText: "validate playlist source snapshot"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			store := newFakeStore()
			playlists := &fakePlaylists{}
			bindingStore := &fakeSourceBindingStore{}
			downloader := &fakeDownloader{}
			service := NewService(Config{
				Store:          store,
				Playlists:      playlists,
				SourceAdapter:  tt.adapter,
				SourceBindings: bindingStore,
				Downloader:     downloader,
			})

			_, err := service.StartImport(context.Background(), uuid.New(), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
			if err == nil || !strings.Contains(err.Error(), tt.wantText) {
				t.Fatalf("StartImport error = %v, want %q", err, tt.wantText)
			}
			if bindingStore.upsertCalls != 0 || bindingStore.calls != 0 {
				t.Fatalf("source binding calls = upsert %d, apply %d; want 0/0", bindingStore.upsertCalls, bindingStore.calls)
			}
			if len(store.jobs) != 0 || len(store.items) != 0 || len(downloader.jobs) != 0 {
				t.Fatalf("side effects after snapshot failure: jobs=%d items=%d downloads=%d, want 0/0/0", len(store.jobs), len(store.items), len(downloader.jobs))
			}
			// The regression this guards: a failed resolution must not leave a
			// local playlist behind. Playlists are created only after the
			// source resolves, so nothing should have been created at all.
			if len(playlists.created) != 0 || len(playlists.deleted) != 0 {
				t.Fatalf("playlist state after resolution failure: created=%d deleted=%d, want 0/0", len(playlists.created), len(playlists.deleted))
			}
		})
	}
}

func TestStartImportResolvedSnapshotReservationFailurePersistsNothing(t *testing.T) {
	store := newFakeStore()
	downloader := &fakeDownloader{}
	bindingStore := &fakeSourceBindingStore{upsertErr: errors.New("binding reservation failed")}
	service := NewService(Config{
		Store:      store,
		Playlists:  &fakePlaylists{},
		Downloader: downloader,
		SourceAdapter: &fakeSourceAdapter{snapshot: playlistsync.Snapshot{
			Source:   playlistsync.Source{Provider: "youtube", PlaylistID: "PLfixture", CanonicalURL: "https://www.youtube.com/playlist?list=PLfixture"},
			Complete: true,
			Entries:  []playlistsync.Entry{{StableID: "entry", SourceURL: "https://www.youtube.com/watch?v=entry"}},
		}},
		SourceBindings: bindingStore,
	})

	_, err := service.StartImport(context.Background(), uuid.New(), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
	if err == nil || !strings.Contains(err.Error(), "reserve playlist source binding") {
		t.Fatalf("StartImport error = %v, want binding reservation failure", err)
	}
	if bindingStore.upsertCalls != 1 || bindingStore.calls != 0 || len(store.jobs) != 0 || len(store.items) != 0 || len(downloader.jobs) != 0 {
		t.Fatalf("reservation failure side effects: upsert=%d apply=%d jobs=%d items=%d downloads=%d, want 1/0/0/0/0", bindingStore.upsertCalls, bindingStore.calls, len(store.jobs), len(store.items), len(downloader.jobs))
	}
}

func TestStartImportResolvedSnapshotEnforcesMaxItemsAfterResolve(t *testing.T) {
	snapshot := playlistsync.Snapshot{
		Source:   playlistsync.Source{Provider: "youtube", PlaylistID: "PLfixture", CanonicalURL: "https://www.youtube.com/playlist?list=PLfixture"},
		Complete: true,
		Entries: []playlistsync.Entry{
			{StableID: "one", SourceURL: "https://www.youtube.com/watch?v=one"},
			{StableID: "two", SourceURL: "https://www.youtube.com/watch?v=two"},
		},
	}
	store := newFakeStore()
	bindingStore := &fakeSourceBindingStore{}
	adapter := &fakeSourceAdapter{snapshot: snapshot}
	service := NewService(Config{
		Store:          store,
		Playlists:      &fakePlaylists{},
		SourceAdapter:  adapter,
		SourceBindings: bindingStore,
		MaxItems:       1,
	})

	_, err := service.StartImport(context.Background(), uuid.New(), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
	if !errors.Is(err, ErrLimitExceeded) {
		t.Fatalf("StartImport error = %v, want ErrLimitExceeded", err)
	}
	if adapter.calls != 1 || bindingStore.calls != 0 {
		t.Fatalf("resolution/apply calls = %d/%d, want 1/0", adapter.calls, bindingStore.calls)
	}
	if len(store.jobs) != 0 || len(store.items) != 0 {
		t.Fatalf("side effects after oversized snapshot: jobs=%d items=%d, want 0/0", len(store.jobs), len(store.items))
	}
}

func TestStartImportResolvedMappingFailureMarksJobFailed(t *testing.T) {
	userID := uuid.MustParse("11111111-1111-1111-1111-111111111111")
	store := newFakeStore()
	bindingStore := &fakeSourceBindingStore{err: errors.New("mapping propagation failed")}
	service := NewService(Config{
		Store:      store,
		Playlists:  &fakePlaylists{},
		Tracks:     &fakeTrackSources{bySourceID: map[string]*db.Track{"known": {ID: 42}}},
		Library:    &fakeLibrary{},
		Selections: &fakeSourceSelections{},
		SourceAdapter: &fakeSourceAdapter{snapshot: playlistsync.Snapshot{
			Source:   playlistsync.Source{Provider: "youtube", PlaylistID: "PLfixture", CanonicalURL: "https://www.youtube.com/playlist?list=PLfixture"},
			Complete: true,
			Entries:  []playlistsync.Entry{{StableID: "known", SourceURL: "https://www.youtube.com/watch?v=known"}},
		}},
		SourceBindings: bindingStore,
	})

	_, err := service.StartImport(context.Background(), userID, ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
	if err == nil || !strings.Contains(err.Error(), "apply playlist source mapping") {
		t.Fatalf("StartImport error = %v, want mapping propagation failure", err)
	}
	if bindingStore.calls != 1 {
		t.Fatalf("ApplyResolvedMapping calls = %d, want 1", bindingStore.calls)
	}
	for _, job := range store.jobs {
		if job.Status != JobStatusFailed {
			t.Fatalf("job status = %q, want %q", job.Status, JobStatusFailed)
		}
	}
}

func TestStartImportPropagatesSourceEntryAssociationFailure(t *testing.T) {
	store := newFakeStore()
	store.associateItemsErr = errors.New("source entry association failed")
	bindingStore := &fakeSourceBindingStore{}
	service := NewService(Config{
		Store:      store,
		Playlists:  &fakePlaylists{},
		Tracks:     &fakeTrackSources{bySourceID: map[string]*db.Track{"known": {ID: 42}}},
		Library:    &fakeLibrary{},
		Selections: &fakeSourceSelections{},
		SourceAdapter: &fakeSourceAdapter{snapshot: playlistsync.Snapshot{
			Source:   playlistsync.Source{Provider: "youtube", PlaylistID: "PLfixture", CanonicalURL: "https://www.youtube.com/playlist?list=PLfixture"},
			Complete: true,
			Entries:  []playlistsync.Entry{{StableID: "known", SourceURL: "https://www.youtube.com/watch?v=known"}},
		}},
		SourceBindings: bindingStore,
	})

	_, err := service.StartImport(context.Background(), uuid.New(), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
	if err == nil || !strings.Contains(err.Error(), "associate playlist import source entries") {
		t.Fatalf("StartImport error = %v, want association failure", err)
	}
	if bindingStore.loadCalls != 1 || len(store.jobs) != 1 {
		t.Fatalf("post-apply state: loads=%d jobs=%d, want 1/1", bindingStore.loadCalls, len(store.jobs))
	}
	for _, job := range store.jobs {
		if job.Status != JobStatusFailed {
			t.Fatalf("job status = %q, want %q", job.Status, JobStatusFailed)
		}
	}
}

func TestAssociateItemsWithSourceEntriesUsesOneBatchForFiveHundredItems(t *testing.T) {
	store := newFakeStore()
	service := &Service{store: store}
	items := make([]ImportItem, 0, DefaultMaxItems)
	sourceEntries := make([]db.PlaylistSourceEntry, 0, DefaultMaxItems)
	for index := 0; index < DefaultMaxItems; index++ {
		itemID := int64(index + 1)
		providerEntryID := fmt.Sprintf("batch-entry-%03d", index)
		item := ImportItem{ID: itemID, SourceID: providerEntryID}
		items = append(items, item)
		store.items[itemID] = &item
		sourceEntries = append(sourceEntries, db.PlaylistSourceEntry{ID: itemID, ProviderEntryID: providerEntryID})
	}

	if err := service.associateItemsWithSourceEntries(context.Background(), items, sourceEntries); err != nil {
		t.Fatalf("associate 500 source entries: %v", err)
	}
	if store.associateItemsCalls != 1 || store.associatedItemCount != DefaultMaxItems {
		t.Fatalf("batch associations = %d calls for %d items, want one call for %d items", store.associateItemsCalls, store.associatedItemCount, DefaultMaxItems)
	}
	for _, itemID := range []int64{1, DefaultMaxItems} {
		item := store.items[itemID]
		if !item.PlaylistSourceEntryID.Valid || item.PlaylistSourceEntryID.Int64 != itemID {
			t.Fatalf("item %d source entry = %+v, want %d", itemID, item.PlaylistSourceEntryID, itemID)
		}
	}
}

func TestStartImportEnumeratorOnlyPathDoesNotUseSourceBindingStore(t *testing.T) {
	store := newFakeStore()
	bindingStore := &fakeSourceBindingStore{}
	service := NewService(Config{
		Store:          store,
		Playlists:      &fakePlaylists{},
		Enumerator:     &fakeEnumerator{entries: []Entry{{SourceID: "unavailable", SourceURL: "https://www.youtube.com/watch?v=unavailable", Unavailable: true}}},
		SourceBindings: bindingStore,
	})

	if _, err := service.StartImport(context.Background(), uuid.New(), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"}); err != nil {
		t.Fatalf("StartImport returned error: %v", err)
	}
	if bindingStore.calls != 0 {
		t.Fatalf("legacy path applied source mappings %d times, want 0", bindingStore.calls)
	}
}

func TestStartImportResolvesSourceMetadataBeforeCreatingThePlaylist(t *testing.T) {
	userID := uuid.MustParse("11111111-1111-1111-1111-111111111111")
	store := newFakeStore()
	playlists := &fakePlaylists{}
	adapter := &fakeSourceAdapter{snapshot: playlistsync.Snapshot{
		Source:   playlistsync.Source{Provider: "youtube", PlaylistID: "PLresolved", CanonicalURL: "https://www.youtube.com/playlist?list=PLresolved", Metadata: playlistsync.SourceMetadata{Title: "Resolved Source Title"}},
		Complete: true,
		Entries:  []playlistsync.Entry{{StableID: "known", SourceURL: "https://www.youtube.com/watch?v=known"}},
	}}
	// The defect was that the local playlist existed before the provider was
	// ever asked. Nothing local may exist at the moment Resolve is called.
	adapter.beforeResolve = func() {
		if len(playlists.created) != 0 {
			t.Errorf("playlist created before source resolution: %+v", playlists.created)
		}
	}
	service := NewService(Config{
		Store:          store,
		Playlists:      playlists,
		Tracks:         &fakeTrackSources{bySourceID: map[string]*db.Track{"known": {ID: 42}}},
		Library:        &fakeLibrary{},
		Selections:     &fakeSourceSelections{},
		SourceAdapter:  adapter,
		SourceBindings: &fakeSourceBindingStore{},
	})

	result, err := service.StartImport(context.Background(), userID, ImportRequest{URL: "https://music.youtube.com/playlist?list=PLresolved"})
	if err != nil {
		t.Fatalf("StartImport returned error: %v", err)
	}
	if adapter.calls != 1 {
		t.Fatalf("adapter calls = %d, want 1", adapter.calls)
	}
	if len(playlists.created) != 1 {
		t.Fatalf("created playlists = %d, want 1", len(playlists.created))
	}
	// No custom name was supplied, so the resolved source title is the name.
	if got := playlists.created[0].Name; got != "Resolved Source Title" {
		t.Fatalf("playlist name = %q, want the resolved source title", got)
	}
	if result.Job.PlaylistID != playlists.created[0].ID {
		t.Fatalf("job playlist ID = %d, want the created playlist %d", result.Job.PlaylistID, playlists.created[0].ID)
	}
	if !result.Job.SourceTitle.Valid || result.Job.SourceTitle.String != "Resolved Source Title" {
		t.Fatalf("job source title = %+v, want the resolved title", result.Job.SourceTitle)
	}
}

func TestStartImportCustomNameOutranksResolvedSourceTitle(t *testing.T) {
	userID := uuid.MustParse("11111111-1111-1111-1111-111111111111")
	playlists := &fakePlaylists{}
	service := NewService(Config{
		Store:      newFakeStore(),
		Playlists:  playlists,
		Tracks:     &fakeTrackSources{bySourceID: map[string]*db.Track{"known": {ID: 42}}},
		Library:    &fakeLibrary{},
		Selections: &fakeSourceSelections{},
		SourceAdapter: &fakeSourceAdapter{snapshot: playlistsync.Snapshot{
			Source:   playlistsync.Source{Provider: "youtube", PlaylistID: "PLresolved", CanonicalURL: "https://www.youtube.com/playlist?list=PLresolved", Metadata: playlistsync.SourceMetadata{Title: "Resolved Source Title"}},
			Complete: true,
			Entries:  []playlistsync.Entry{{StableID: "known", SourceURL: "https://www.youtube.com/watch?v=known"}},
		}},
		SourceBindings: &fakeSourceBindingStore{},
	})

	result, err := service.StartImport(context.Background(), userID, ImportRequest{URL: "https://music.youtube.com/playlist?list=PLresolved", Name: "  My Custom Name  "})
	if err != nil {
		t.Fatalf("StartImport returned error: %v", err)
	}
	if len(playlists.created) != 1 {
		t.Fatalf("created playlists = %d, want 1", len(playlists.created))
	}
	// The user's name is authoritative: the source title is recorded on the job
	// but must not replace what the user typed.
	if got := playlists.created[0].Name; got != "My Custom Name" {
		t.Fatalf("playlist name = %q, want the custom name", got)
	}
	if !result.Job.SourceTitle.Valid || result.Job.SourceTitle.String != "Resolved Source Title" {
		t.Fatalf("job source title = %+v, want the resolved title recorded alongside the custom name", result.Job.SourceTitle)
	}
}

// A deterministically bad source URL (not a playlist URL at all, or a snapshot
// whose identity does not match the request) can never succeed on retry, so it
// must not be reported as a retryable provider failure. Before this split, the
// API told the user to retry a request that could never work.
func TestStartImportClassifiesDeterministicSourceRejectionAsInvalidURL(t *testing.T) {
	store := newFakeStore()
	playlists := &fakePlaylists{}
	service := NewService(Config{
		Store:          store,
		Playlists:      playlists,
		SourceAdapter:  &fakeSourceAdapter{err: fmt.Errorf("%w: YouTube playlist ID is missing", playlistsync.ErrInvalidSnapshot)},
		SourceBindings: &fakeSourceBindingStore{},
	})

	_, err := service.StartImport(context.Background(), uuid.New(), ImportRequest{URL: "https://www.youtube.com/watch?v=notaplaylist"})
	if !errors.Is(err, ErrInvalidURL) {
		t.Fatalf("StartImport error = %v, want ErrInvalidURL", err)
	}
	if errors.Is(err, ErrSourceResolution) {
		t.Fatalf("StartImport error = %v, must not also classify as retryable ErrSourceResolution", err)
	}
	if len(playlists.created) != 0 || len(store.jobs) != 0 {
		t.Fatalf("side effects after a deterministic rejection: playlists=%d jobs=%d, want 0/0", len(playlists.created), len(store.jobs))
	}
}

// A provider-side failure is the retryable case: the same request can succeed
// later, so it must not be flattened into ErrInvalidURL.
func TestStartImportClassifiesProviderFailureAsRetryable(t *testing.T) {
	service := NewService(Config{
		Store:          newFakeStore(),
		Playlists:      &fakePlaylists{},
		SourceAdapter:  &fakeSourceAdapter{err: fmt.Errorf("%w: provider unavailable", playlistsync.ErrIncompleteSnapshot)},
		SourceBindings: &fakeSourceBindingStore{},
	})

	_, err := service.StartImport(context.Background(), uuid.New(), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
	if !errors.Is(err, ErrSourceResolution) {
		t.Fatalf("StartImport error = %v, want ErrSourceResolution", err)
	}
	if errors.Is(err, ErrInvalidURL) {
		t.Fatalf("StartImport error = %v, must not classify a provider failure as an invalid URL", err)
	}
}

func TestStartImportResolutionFailureLeavesNoOrphanPlaylist(t *testing.T) {
	// The orphan-playlist regression is asserted against the shared resolution
	// failure table in TestStartImportResolvedSnapshotFailurePersistsNothing.
	// This case covers the enumerator path, whose failure returns before any
	// local row exists and must still be classified as retryable rather than
	// as a deterministic rejection.
	store := newFakeStore()
	playlists := &fakePlaylists{}
	bindingStore := &fakeSourceBindingStore{}
	service := NewService(Config{
		Store:          store,
		Playlists:      playlists,
		SourceAdapter:  &fakeSourceAdapter{err: errors.New("provider unavailable")},
		SourceBindings: bindingStore,
		Downloader:     &fakeDownloader{},
	})

	_, err := service.StartImport(context.Background(), uuid.New(), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
	if err == nil {
		t.Fatal("StartImport succeeded, want a resolution failure")
	}
	// Retryable and actionable: callers branch on this sentinel.
	if !errors.Is(err, ErrSourceResolution) {
		t.Fatalf("StartImport error = %v, want ErrSourceResolution", err)
	}
	if len(playlists.created) != 0 || len(playlists.deleted) != 0 {
		t.Fatalf("orphan playlist state: created=%d deleted=%d, want 0/0", len(playlists.created), len(playlists.deleted))
	}
	if len(store.jobs) != 0 || len(store.items) != 0 || bindingStore.upsertCalls != 0 {
		t.Fatalf("side effects after resolution failure: jobs=%d items=%d binding upserts=%d, want 0/0/0", len(store.jobs), len(store.items), bindingStore.upsertCalls)
	}
}

// A resolution failure must be distinguishable from a generic enumeration
// failure so the API can answer with a retryable status instead of a bare 500.
func TestStartImportEnumeratorResolutionFailureIsRetryable(t *testing.T) {
	store := newFakeStore()
	playlists := &fakePlaylists{}
	service := NewService(Config{
		Store:      store,
		Playlists:  playlists,
		Enumerator: &fakeEnumerator{err: errors.New("yt-dlp is not installed")},
	})

	_, err := service.StartImport(context.Background(), uuid.New(), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
	if !errors.Is(err, ErrSourceResolution) {
		t.Fatalf("StartImport error = %v, want ErrSourceResolution", err)
	}
	if !strings.Contains(err.Error(), "yt-dlp is not installed") {
		t.Fatalf("StartImport error = %v, want the underlying cause preserved", err)
	}
	if len(playlists.created) != 0 || len(store.jobs) != 0 {
		t.Fatalf("side effects after enumerate failure: playlists=%d jobs=%d, want 0/0", len(playlists.created), len(store.jobs))
	}
}

// Provisioning that fails after the playlist exists must not strand an empty
// playlist the user never asked for.
func TestStartImportRollsBackPlaylistWhenLaterProvisioningFails(t *testing.T) {
	tests := []struct {
		name          string
		bindingStore  *fakeSourceBindingStore
		store         *fakeStore
		wantErrSubstr string
	}{
		{name: "binding reservation fails", bindingStore: &fakeSourceBindingStore{upsertErr: errors.New("binding reservation failed")}, wantErrSubstr: "reserve playlist source binding"},
		{name: "job creation fails", bindingStore: &fakeSourceBindingStore{}, store: func() *fakeStore {
			s := newFakeStore()
			s.createJobErr = errors.New("insert import job failed")
			return s
		}(), wantErrSubstr: "create playlist import job"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			store := tt.store
			if store == nil {
				store = newFakeStore()
			}
			playlists := &fakePlaylists{}
			service := NewService(Config{
				Store:      store,
				Playlists:  playlists,
				Tracks:     &fakeTrackSources{bySourceID: map[string]*db.Track{}},
				Selections: &fakeSourceSelections{},
				Downloader: &fakeDownloader{},
				SourceAdapter: &fakeSourceAdapter{snapshot: playlistsync.Snapshot{
					Source:   playlistsync.Source{Provider: "youtube", PlaylistID: "PLfixture", CanonicalURL: "https://www.youtube.com/playlist?list=PLfixture"},
					Complete: true,
					Entries:  []playlistsync.Entry{{StableID: "entry", SourceURL: "https://www.youtube.com/watch?v=entry"}},
				}},
				SourceBindings: tt.bindingStore,
			})

			_, err := service.StartImport(context.Background(), uuid.New(), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
			if err == nil || !strings.Contains(err.Error(), tt.wantErrSubstr) {
				t.Fatalf("StartImport error = %v, want %q", err, tt.wantErrSubstr)
			}
			if len(playlists.created) != 1 {
				t.Fatalf("created playlists = %d, want 1", len(playlists.created))
			}
			if len(playlists.deleted) != 1 || playlists.deleted[0] != playlists.created[0].ID {
				t.Fatalf("playlist rollback = %v, want the created playlist %d deleted", playlists.deleted, playlists.created[0].ID)
			}
			if strings.Contains(err.Error(), "orphaned playlist") {
				t.Fatalf("StartImport error = %v, want a clean rollback with no orphan notice", err)
			}
		})
	}
}

// captureLog redirects the standard logger for one test and restores it through
// t.Cleanup, so a failed assertion or panic cannot leak the buffer into the
// tests that run after it.
func captureLog(t *testing.T) *bytes.Buffer {
	t.Helper()
	var logged bytes.Buffer
	previousWriter, previousFlags := log.Writer(), log.Flags()
	log.SetOutput(&logged)
	log.SetFlags(0)
	t.Cleanup(func() {
		log.SetOutput(previousWriter)
		log.SetFlags(previousFlags)
	})
	return &logged
}

func rollbackTestService(t *testing.T, playlists *fakePlaylists, bindingStore *fakeSourceBindingStore, store *fakeStore, cause error) *Service {
	t.Helper()
	if store == nil {
		store = newFakeStore()
	}
	if cause != nil {
		store.createJobErr = cause
	}
	return newRollbackService(playlists, bindingStore, store)
}

func newRollbackService(playlists *fakePlaylists, bindingStore *fakeSourceBindingStore, store *fakeStore) *Service {
	return NewService(Config{
		Store:      store,
		Playlists:  playlists,
		Tracks:     &fakeTrackSources{bySourceID: map[string]*db.Track{}},
		Selections: &fakeSourceSelections{},
		Downloader: &fakeDownloader{},
		SourceAdapter: &fakeSourceAdapter{snapshot: playlistsync.Snapshot{
			Source:   playlistsync.Source{Provider: "youtube", PlaylistID: "PLfixture", CanonicalURL: "https://www.youtube.com/playlist?list=PLfixture"},
			Complete: true,
			Entries:  []playlistsync.Entry{{StableID: "entry", SourceURL: "https://www.youtube.com/watch?v=entry"}},
		}},
		SourceBindings: bindingStore,
	})
}

// A rollback whose DELETE fails leaves the orphan playlist this change exists
// to prevent, so it must be logged and named in the returned error rather than
// swallowed. The returned error still wraps only the provisioning error, so the
// API keeps classifying the original failure the way it did before.
func TestStartImportRollbackFailureIsLoggedAndReported(t *testing.T) {
	rollbackErr := errors.New("delete playlist failed")
	bindingErr := errors.New("binding reservation failed")
	jobErr := errors.New("insert import job failed")
	tests := []struct {
		name         string
		bindingStore *fakeSourceBindingStore
		store        *fakeStore
		cause        error
		wantLog      string
	}{
		{
			name:         "binding reservation fails",
			bindingStore: &fakeSourceBindingStore{upsertErr: bindingErr},
			cause:        bindingErr,
			wantLog:      "binding reservation failed",
		},
		{
			name:         "job creation fails",
			bindingStore: &fakeSourceBindingStore{},
			store:        func() *fakeStore { s := newFakeStore(); s.createJobErr = jobErr; return s }(),
			cause:        jobErr,
			wantLog:      "insert import job failed",
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			playlists := &fakePlaylists{deleteErr: rollbackErr}
			service := rollbackTestService(t, playlists, tt.bindingStore, tt.store, nil)
			logged := captureLog(t)

			_, err := service.StartImport(context.Background(), uuid.New(), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
			if err == nil {
				t.Fatal("StartImport returned no error, want the provisioning failure")
			}
			if !errors.Is(err, tt.cause) {
				t.Fatalf("StartImport error = %v, want errors.Is to match the provisioning cause", err)
			}
			if errors.Is(err, rollbackErr) {
				t.Fatalf("StartImport error = %v, want the rollback failure reported as text only, not wrapped", err)
			}
			if !strings.Contains(err.Error(), "playlist rollback failed") || !strings.Contains(err.Error(), rollbackErr.Error()) {
				t.Fatalf("StartImport error = %v, want it to name the failed rollback and its cause", err)
			}
			if !strings.Contains(err.Error(), fmt.Sprintf("orphaned playlist %d", playlists.created[0].ID)) {
				t.Fatalf("StartImport error = %v, want the orphaned playlist id named", err)
			}
			if len(playlists.deleted) != 1 || playlists.deleted[0] != playlists.created[0].ID {
				t.Fatalf("playlist rollback = %v, want the created playlist %d attempted for delete", playlists.deleted, playlists.created[0].ID)
			}
			want := fmt.Sprintf("playlistimport: playlist %d rollback failed after %s: %s\n", playlists.created[0].ID, tt.wantLog, rollbackErr)
			if logged.String() != want {
				t.Fatalf("log = %q, want %q", logged.String(), want)
			}
		})
	}
}

// A delete that removed no row means there is no orphan, so the rollback is a
// success: the cause comes back unchanged and nothing is logged. Wrapping
// db.ErrPlaylistNotFound would also let the API answer 404 for a failure that
// was never about the playlist's absence.
func TestStartImportRollbackOfMissingPlaylistIsNotAFailure(t *testing.T) {
	cause := errors.New("insert import job failed")
	playlists := &fakePlaylists{deleteErr: db.ErrPlaylistNotFound}
	service := rollbackTestService(t, playlists, &fakeSourceBindingStore{}, nil, cause)
	logged := captureLog(t)

	_, err := service.StartImport(context.Background(), uuid.New(), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
	if !errors.Is(err, cause) {
		t.Fatalf("StartImport error = %v, want errors.Is to match the provisioning cause", err)
	}
	if errors.Is(err, db.ErrPlaylistNotFound) {
		t.Fatalf("StartImport error = %v, want the missing-row delete error not to reach the caller", err)
	}
	if strings.Contains(err.Error(), "rollback") {
		t.Fatalf("StartImport error = %v, want a clean rollback message", err)
	}
	if logged.String() != "" {
		t.Fatalf("log = %q, want nothing logged for a rollback that removed no row", logged.String())
	}
}

type failingGuardConnector struct{ err error }

func (c failingGuardConnector) Connect(context.Context) (driver.Conn, error) { return nil, c.err }
func (failingGuardConnector) Driver() driver.Driver                          { return nil }

func TestStartImportRollbackAfterGuardFailure(t *testing.T) {
	cause := errors.New("guard connection unavailable")
	pool := sql.OpenDB(failingGuardConnector{err: cause})
	t.Cleanup(func() { _ = pool.Close() })
	playlists := &fakePlaylists{}
	service := newRollbackService(playlists, &fakeSourceBindingStore{}, newFakeStore())
	service.store = NewImportRepository(&db.DB{DB: pool})
	_, err := service.StartImport(context.Background(), uuid.New(), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
	if !errors.Is(err, cause) {
		t.Fatalf("expected guard connection failure, got %v", err)
	}
	if len(playlists.created) != 1 || len(playlists.deleted) != 1 || playlists.deleted[0] != playlists.created[0].ID {
		t.Fatalf("expected rollback of new playlist, created=%d deleted=%v", len(playlists.created), playlists.deleted)
	}
}

// The step that failed may have canceled ctx, which is what a client
// disconnect does. The rollback delete must still run, so it gets its own
// context rather than the canceled one.
func TestStartImportRollbackDeleteRunsOnUncancelledContext(t *testing.T) {
	cause := errors.New("insert import job failed")
	rollbackErr := errors.New("delete playlist failed")
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	playlists := &fakePlaylists{deleteErr: rollbackErr}
	// The failing step is the one that cancels: CreateJob cancels the request
	// context and then fails, exactly as a client disconnect mid-request would.
	store := newFakeStore()
	store.createJobErr = cause
	var failedAt time.Time
	store.beforeCreateJob = func() {
		cancel()
		failedAt = time.Now()
	}
	service := newRollbackService(playlists, &fakeSourceBindingStore{}, store)
	logged := captureLog(t)

	_, err := service.StartImport(ctx, uuid.New(), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
	if err == nil {
		t.Fatal("StartImport returned no error, want the provisioning failure")
	}
	if !errors.Is(err, cause) {
		t.Fatalf("StartImport error = %v, want errors.Is to match the provisioning cause", err)
	}
	if ctx.Err() == nil {
		t.Fatal("request context was not canceled by the failing step")
	}
	if len(playlists.deleteObserved) != 1 {
		t.Fatalf("rollback deletes = %d, want 1", len(playlists.deleteObserved))
	}
	observed := playlists.deleteObserved[0]
	if observed.err != nil {
		t.Fatalf("rollback delete context error = %v, want an uncancelled context", observed.err)
	}
	if observed.deadline.Before(failedAt.Add(5*time.Second)) || observed.deadline.After(time.Now().Add(5*time.Second)) {
		t.Fatalf("rollback deadline = %v, want five seconds from cleanup start", observed.deadline)
	}
	if !strings.Contains(err.Error(), rollbackErr.Error()) {
		t.Fatalf("StartImport error = %v, want the rollback failure reported as text", err)
	}
	wantLog := fmt.Sprintf("playlistimport: playlist %d rollback failed after %s: %s\n", playlists.created[0].ID, cause, rollbackErr)
	if logged.String() != wantLog {
		t.Fatalf("log = %q, want %q", logged.String(), wantLog)
	}
}

// Import-into-existing keeps its own contract: the target playlist is owned by
// the caller, so it is never created and never rolled back.
func TestStartImportIntoExistingPlaylistDoesNotCreateOrRollBack(t *testing.T) {
	userID := uuid.MustParse("11111111-1111-1111-1111-111111111111")
	existingID := int64(777)
	playlists := &fakePlaylists{}
	bindingStore := &fakeSourceBindingStore{upsertErr: errors.New("binding reservation failed")}
	service := NewService(Config{
		Store:          newFakeStore(),
		Playlists:      playlists,
		Tracks:         &fakeTrackSources{bySourceID: map[string]*db.Track{}},
		Selections:     &fakeSourceSelections{},
		Downloader:     &fakeDownloader{},
		SourceAdapter:  &fakeSourceAdapter{snapshot: playlistsync.Snapshot{Source: playlistsync.Source{Provider: "youtube", PlaylistID: "PLfixture", CanonicalURL: "https://www.youtube.com/playlist?list=PLfixture"}, Complete: true, Entries: []playlistsync.Entry{{StableID: "entry", SourceURL: "https://www.youtube.com/watch?v=entry"}}}},
		SourceBindings: bindingStore,
	})

	_, err := service.StartImport(context.Background(), userID, ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture", PlaylistID: &existingID})
	if err == nil || !strings.Contains(err.Error(), "reserve playlist source binding") {
		t.Fatalf("StartImport error = %v, want binding reservation failure", err)
	}
	if len(playlists.created) != 0 || len(playlists.deleted) != 0 {
		t.Fatalf("existing-playlist import created/deleted playlists: created=%d deleted=%d, want 0/0", len(playlists.created), len(playlists.deleted))
	}
}

// A foreign playlist must be rejected before the provider is contacted.
func TestStartImportIntoForeignPlaylistRejectsBeforeResolving(t *testing.T) {
	foreignID := int64(888)
	adapter := &fakeSourceAdapter{snapshot: playlistsync.Snapshot{Complete: true}}
	playlists := &fakePlaylists{ownedBy: uuid.New()}
	service := NewService(Config{Store: newFakeStore(), Playlists: playlists, SourceAdapter: adapter, SourceBindings: &fakeSourceBindingStore{}})

	_, err := service.StartImport(context.Background(), uuid.MustParse("11111111-1111-1111-1111-111111111111"), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture", PlaylistID: &foreignID})
	if !errors.Is(err, db.ErrPlaylistNotOwned) {
		t.Fatalf("StartImport error = %v, want ErrPlaylistNotOwned", err)
	}
	if adapter.calls != 0 {
		t.Fatalf("adapter calls = %d, want 0: ownership must be checked before provider work", adapter.calls)
	}
}

// The legacy enumerator path keeps its established oversized-import contract:
// the job records the failure rather than the whole request vanishing. Only the
// ordering against playlist creation changed, so the playlist now exists at
// that point and the recorded failure is still reachable by the user.
func TestStartImportEnumeratorLimitFailureStillRecordsFailedJob(t *testing.T) {
	store := newFakeStore()
	playlists := &fakePlaylists{}
	downloader := &fakeDownloader{}
	service := NewService(Config{
		Store:      store,
		Playlists:  playlists,
		Tracks:     &fakeTrackSources{bySourceID: map[string]*db.Track{}},
		Downloader: downloader,
		Enumerator: &fakeEnumerator{entries: []Entry{{SourceID: "1", SourceURL: "https://youtu.be/1"}, {SourceID: "2", SourceURL: "https://youtu.be/2"}}},
		MaxItems:   1,
	})

	_, err := service.StartImport(context.Background(), uuid.New(), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
	if !errors.Is(err, ErrLimitExceeded) {
		t.Fatalf("StartImport error = %v, want ErrLimitExceeded", err)
	}
	if len(downloader.jobs) != 0 {
		t.Fatalf("downloads queued despite limit failure: %d", len(downloader.jobs))
	}
	if len(store.jobs) != 1 {
		t.Fatalf("jobs created = %d, want the 1 failed job record", len(store.jobs))
	}
	for _, job := range store.jobs {
		if job.Status != JobStatusFailed || !job.Error.Valid || job.Error.String != ErrLimitExceeded.Error() {
			t.Fatalf("job = %+v, want failed job recording %q", job, ErrLimitExceeded.Error())
		}
	}
}

func TestStartImportRejectsPlaylistsOverLimitBeforeQueueing(t *testing.T) {
	ctx := context.Background()
	store := newFakeStore()
	dl := &fakeDownloader{}
	service := NewService(Config{
		Store:      store,
		Playlists:  &fakePlaylists{},
		Tracks:     &fakeTrackSources{bySourceID: map[string]*db.Track{}},
		Downloader: dl,
		Enumerator: &fakeEnumerator{entries: []Entry{{SourceID: "1", SourceURL: "https://youtu.be/1"}, {SourceID: "2", SourceURL: "https://youtu.be/2"}}},
		MaxItems:   1,
	})

	_, err := service.StartImport(ctx, uuid.New(), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
	if !errors.Is(err, ErrLimitExceeded) {
		t.Fatalf("StartImport error = %v, want ErrLimitExceeded", err)
	}
	if len(dl.jobs) != 0 {
		t.Fatalf("downloads queued despite limit failure: %d", len(dl.jobs))
	}
}

func TestValidatePlaylistURLRejectsCousinHosts(t *testing.T) {
	tests := []struct {
		name    string
		rawURL  string
		wantErr bool
	}{
		{name: "youtube exact", rawURL: "https://youtube.com/playlist?list=PLfixture"},
		{name: "youtube subdomain", rawURL: "https://www.youtube.com/playlist?list=PLfixture"},
		{name: "music youtube", rawURL: "https://music.youtube.com/playlist?list=PLfixture"},
		{name: "youtu be exact", rawURL: "https://youtu.be/fixture"},
		{name: "youtu be subdomain", rawURL: "https://m.youtu.be/fixture"},
		{name: "youtube substring attacker", rawURL: "https://youtube.com.attacker.example/playlist?list=PLfixture", wantErr: true},
		{name: "youtu be substring attacker", rawURL: "https://youtu.be.attacker.example/fixture", wantErr: true},
		{name: "youtube cousin", rawURL: "https://evil-youtube.com/playlist?list=PLfixture", wantErr: true},
		{name: "non youtube", rawURL: "https://example.com/playlist?list=PLfixture", wantErr: true},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			err := validatePlaylistURL(tt.rawURL)
			if tt.wantErr && !errors.Is(err, ErrInvalidURL) {
				t.Fatalf("validatePlaylistURL(%q) error = %v, want ErrInvalidURL", tt.rawURL, err)
			}
			if !tt.wantErr && err != nil {
				t.Fatalf("validatePlaylistURL(%q) returned error: %v", tt.rawURL, err)
			}
		})
	}
}

func TestStartImportMarksJobFailedWhenCreateItemFails(t *testing.T) {
	ctx := context.Background()
	store := newFakeStore()
	store.createItemErr = errors.New("insert import item failed")
	service := NewService(Config{
		Store:      store,
		Playlists:  &fakePlaylists{},
		Tracks:     &fakeTrackSources{bySourceID: map[string]*db.Track{}},
		Downloader: &fakeDownloader{},
		Enumerator: &fakeEnumerator{entries: []Entry{{SourceID: "new", SourceURL: "https://www.youtube.com/watch?v=new", Title: "New"}}},
		MaxItems:   10,
	})

	_, err := service.StartImport(ctx, uuid.MustParse("11111111-1111-1111-1111-111111111111"), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
	if err == nil || !strings.Contains(err.Error(), "create playlist import item") {
		t.Fatalf("StartImport error = %v, want create item failure", err)
	}
	if len(store.jobs) != 1 {
		t.Fatalf("jobs created = %d, want 1", len(store.jobs))
	}
	for _, job := range store.jobs {
		if job.Status != JobStatusFailed {
			t.Fatalf("job status = %q, want %q", job.Status, JobStatusFailed)
		}
		if !job.Error.Valid || !strings.Contains(job.Error.String, "create playlist import item") {
			t.Fatalf("job error = %+v, want create item failure", job.Error)
		}
	}
}

func TestStartImportFailsItemBeforeEnqueueWhenTrustedJobPersistenceFails(t *testing.T) {
	store := newFakeStore()
	downloader := &fakeDownloader{}
	selections := &fakeSourceSelections{}
	ingestion := &fakeTrustedIngestion{createErr: errors.New("persist durable job")}
	service := NewService(Config{Store: store, Playlists: &fakePlaylists{}, Tracks: &fakeTrackSources{bySourceID: map[string]*db.Track{}}, Downloader: downloader, Selections: selections, Ingestion: ingestion, Enumerator: &fakeEnumerator{entries: []Entry{{SourceID: "new", SourceURL: "https://www.youtube.com/watch?v=new", Title: "New"}}}})
	result, err := service.StartImport(context.Background(), uuid.MustParse("11111111-1111-1111-1111-111111111111"), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
	if err != nil {
		t.Fatal(err)
	}
	if len(downloader.jobs) != 0 || len(selections.created) != 1 || result.Items[0].Status != ItemStatusFailed {
		t.Fatalf("download/decision/item = %d/%d/%+v", len(downloader.jobs), len(selections.created), result.Items[0])
	}
}

func TestStartImportNormalizesURLOnlyEntriesAndKeepsPlaylistIntentQualityHonest(t *testing.T) {
	store := newFakeStore()
	selections := &fakeSourceSelections{}
	service := NewService(Config{Store: store, Playlists: &fakePlaylists{}, Tracks: &fakeTrackSources{bySourceID: map[string]*db.Track{}}, Downloader: &fakeDownloader{}, Selections: selections, Ingestion: &fakeTrustedIngestion{}, Enumerator: &fakeEnumerator{entries: []Entry{{SourceURL: "https://youtu.be/dQw4w9WgXcQ", Title: "URL only"}}}})
	result, err := service.StartImport(context.Background(), uuid.New(), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
	if err != nil {
		t.Fatal(err)
	}
	if result.Items[0].SourceID != "dQw4w9WgXcQ" || len(selections.candidates) != 1 {
		t.Fatalf("url-only item = %#v candidates=%#v", result.Items[0], selections.candidates)
	}
	quality := selections.candidates[0].SourceQuality
	if selections.created[0].Origin != db.SourceSelectionOriginPlaylistExplicit || quality.Score != 0 || quality.Confidence != 0 || quality.Classification != "unknown" || quality.Recommendation != "review" {
		t.Fatalf("playlist quality = %#v decision=%#v", quality, selections.created[0])
	}
}

func TestStartImportRejectsUnresolvableURLOnlyEntryBeforeTrustedDecision(t *testing.T) {
	store := newFakeStore()
	selections := &fakeSourceSelections{}
	service := NewService(Config{Store: store, Playlists: &fakePlaylists{}, Tracks: &fakeTrackSources{bySourceID: map[string]*db.Track{}}, Downloader: &fakeDownloader{}, Selections: selections, Ingestion: &fakeTrustedIngestion{}, Enumerator: &fakeEnumerator{entries: []Entry{{SourceURL: "https://www.youtube.com/watch", Title: "Broken"}}}})
	result, err := service.StartImport(context.Background(), uuid.New(), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
	if err != nil {
		t.Fatal(err)
	}
	if result.Items[0].Status != ItemStatusFailed || !strings.Contains(result.Items[0].Error.String, "does not resolve") || len(selections.created) != 0 {
		t.Fatalf("url-only rejection = %#v decisions=%d", result.Items[0], len(selections.created))
	}
}

func TestStartImportRetriesQueuedItemPersistenceWithoutDuplicateDownload(t *testing.T) {
	store := newFakeStore()
	store.markQueuedErrs = []error{errors.New("temporary item store failure")}
	downloader := &fakeDownloader{}
	service := NewService(Config{Store: store, Playlists: &fakePlaylists{}, Tracks: &fakeTrackSources{bySourceID: map[string]*db.Track{}}, Downloader: downloader, Selections: &fakeSourceSelections{}, Ingestion: &fakeTrustedIngestion{}, Enumerator: &fakeEnumerator{entries: []Entry{{SourceID: "new", SourceURL: "https://www.youtube.com/watch?v=new", Title: "New"}}}})
	result, err := service.StartImport(context.Background(), uuid.New(), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
	if err != nil || result.Items[0].Status != ItemStatusQueued || len(downloader.jobs) != 1 || store.markQueuedCalls != 2 {
		t.Fatalf("queued retry result=%#v err=%v downloads=%d calls=%d", result, err, len(downloader.jobs), store.markQueuedCalls)
	}
}

func TestStartImportPropagatesPersistentQueuedItemStoreFailure(t *testing.T) {
	store := newFakeStore()
	store.markQueuedErrs = []error{errors.New("first failure"), errors.New("retry failure")}
	downloader := &fakeDownloader{}
	service := NewService(Config{Store: store, Playlists: &fakePlaylists{}, Tracks: &fakeTrackSources{bySourceID: map[string]*db.Track{}}, Downloader: downloader, Selections: &fakeSourceSelections{}, Ingestion: &fakeTrustedIngestion{}, Enumerator: &fakeEnumerator{entries: []Entry{{SourceID: "new", SourceURL: "https://www.youtube.com/watch?v=new", Title: "New"}}}})
	_, err := service.StartImport(context.Background(), uuid.New(), ImportRequest{URL: "https://www.youtube.com/playlist?list=PLfixture"})
	if err == nil || !strings.Contains(err.Error(), "mark playlist import item queued") || len(downloader.jobs) != 1 || store.markQueuedCalls != 2 {
		t.Fatalf("persistent queue-item error=%v downloads=%d calls=%d", err, len(downloader.jobs), store.markQueuedCalls)
	}
}

type fakeStore struct {
	jobs                map[uuid.UUID]*ImportJob
	items               map[int64]*ImportItem
	next                int64
	createItemErr       error
	associateItemsErr   error
	associateItemsCalls int
	associatedItemCount int
	markQueuedErrs      []error
	markQueuedCalls     int
	createJobErr        error
	// beforeCreateJob runs inside CreateJob before the error is returned, so a
	// test can cancel its own context at the moment the step fails.
	beforeCreateJob func()
}

func newFakeStore() *fakeStore {
	return &fakeStore{jobs: map[uuid.UUID]*ImportJob{}, items: map[int64]*ImportItem{}, next: 1}
}

func (s *fakeStore) CreateJob(_ context.Context, job *ImportJob) error {
	if s.beforeCreateJob != nil {
		s.beforeCreateJob()
	}
	if s.createJobErr != nil {
		return s.createJobErr
	}
	now := time.Now()
	job.CreatedAt = now
	job.UpdatedAt = now
	copy := *job
	s.jobs[job.ID] = &copy
	return nil
}

func (s *fakeStore) GetJob(_ context.Context, id uuid.UUID) (*ImportJob, error) {
	job := s.jobs[id]
	if job == nil {
		return nil, ErrNotFound
	}
	copy := *job
	return &copy, nil
}

func (s *fakeStore) ListItems(_ context.Context, jobID uuid.UUID) ([]ImportItem, error) {
	out := []ImportItem{}
	for _, item := range s.items {
		if item.ImportJobID == jobID {
			out = append(out, *item)
		}
	}
	return out, nil
}

func (s *fakeStore) CreateItem(_ context.Context, item *ImportItem) error {
	if s.createItemErr != nil {
		return s.createItemErr
	}
	item.ID = s.next
	s.next++
	copy := *item
	s.items[item.ID] = &copy
	return nil
}
func (s *fakeStore) AssociateItemSourceEntries(_ context.Context, associations []ItemSourceEntryAssociation) error {
	s.associateItemsCalls++
	s.associatedItemCount += len(associations)
	if s.associateItemsErr != nil {
		return s.associateItemsErr
	}
	for _, association := range associations {
		item := s.items[association.ItemID]
		item.PlaylistSourceEntryID = sql.NullInt64{Int64: association.SourceEntryID, Valid: true}
	}
	return nil
}
func (s *fakeStore) MarkItemQueued(_ context.Context, itemID int64, downloadJobID string) error {
	s.markQueuedCalls++
	if len(s.markQueuedErrs) > 0 {
		err := s.markQueuedErrs[0]
		s.markQueuedErrs = s.markQueuedErrs[1:]
		return err
	}
	item := s.items[itemID]
	item.Status = ItemStatusQueued
	item.DownloadJobID = sql.NullString{String: downloadJobID, Valid: true}
	return nil
}
func (s *fakeStore) MarkItemImported(_ context.Context, itemID int64, trackID int64) error {
	item := s.items[itemID]
	item.Status = ItemStatusImported
	item.TrackID = sql.NullInt64{Int64: trackID, Valid: true}
	return nil
}
func (s *fakeStore) MarkItemFailed(_ context.Context, itemID int64, message string) error {
	item := s.items[itemID]
	item.Status = ItemStatusFailed
	item.Error = sql.NullString{String: message, Valid: true}
	return nil
}
func (s *fakeStore) MarkJobFailed(_ context.Context, jobID uuid.UUID, message string) error {
	job := s.jobs[jobID]
	job.Status = JobStatusFailed
	job.Error = sql.NullString{String: message, Valid: true}
	return nil
}
func (s *fakeStore) RefreshJobCounts(_ context.Context, jobID uuid.UUID) error {
	job := s.jobs[jobID]
	job.TotalItems, job.ImportedItems, job.QueuedItems, job.FailedItems, job.SkippedItems = 0, 0, 0, 0, 0
	for _, item := range s.items {
		if item.ImportJobID != jobID {
			continue
		}
		job.TotalItems++
		switch item.Status {
		case ItemStatusImported:
			job.ImportedItems++
		case ItemStatusQueued, ItemStatusPending:
			job.QueuedItems++
		case ItemStatusFailed:
			job.FailedItems++
		case ItemStatusSkippedDuplicate:
			job.SkippedItems++
		}
	}
	if job.QueuedItems > 0 {
		job.Status = JobStatusImporting
	} else if job.FailedItems > 0 && job.ImportedItems+job.SkippedItems == 0 {
		job.Status = JobStatusFailed
	} else if job.FailedItems > 0 {
		job.Status = JobStatusPartialFailure
	} else {
		job.Status = JobStatusComplete
	}
	return nil
}

type fakePlaylists struct {
	added []struct {
		trackID  int64
		position int
	}
	created []*db.Playlist
	deleted []int64
	// deleteObserved records what the delete saw at call time: the context's
	// error and whether it carries a deadline. The context itself is not kept,
	// because discardPlaylist cancels it when it returns.
	deleteObserved []deleteObservation
	createErr      error
	deleteErr      error
	ownedBy        uuid.UUID
}

type deleteObservation struct {
	err      error
	deadline time.Time
}

func (p *fakePlaylists) Create(_ context.Context, playlist *db.Playlist) error {
	if p.createErr != nil {
		return p.createErr
	}
	playlist.ID = 1001
	copy := *playlist
	p.created = append(p.created, &copy)
	return nil
}
func (p *fakePlaylists) Delete(ctx context.Context, id int64) error {
	p.deleted = append(p.deleted, id)
	deadline, _ := ctx.Deadline()
	p.deleteObserved = append(p.deleteObserved, deleteObservation{err: ctx.Err(), deadline: deadline})
	return p.deleteErr
}
func (p *fakePlaylists) GetByID(_ context.Context, id int64) (*db.Playlist, error) {
	owner := uuid.MustParse("11111111-1111-1111-1111-111111111111")
	if p.ownedBy != uuid.Nil {
		owner = p.ownedBy
	}
	return &db.Playlist{ID: id, UserID: owner}, nil
}
func (p *fakePlaylists) AddTrackAtPosition(_ context.Context, _ int64, trackID int64, position int) error {
	p.added = append(p.added, struct {
		trackID  int64
		position int
	}{trackID: trackID, position: position})
	return nil
}

type fakeTrackSources struct{ bySourceID map[string]*db.Track }

func (s *fakeTrackSources) FindTrackBySource(_ context.Context, _, sourceID, _ string) (*db.Track, error) {
	if t := s.bySourceID[sourceID]; t != nil {
		return t, nil
	}
	return nil, db.ErrTrackNotFound
}

type fakeLibrary struct{ added map[int64]uuid.UUID }

func (l *fakeLibrary) AddTrackToLibrary(_ context.Context, userID uuid.UUID, trackID int64) (*db.LibraryEntry, error) {
	if l.added == nil {
		l.added = map[int64]uuid.UUID{}
	}
	l.added[trackID] = userID
	return &db.LibraryEntry{UserID: userID, TrackID: trackID}, nil
}

type fakeDownloader struct{ jobs []*download.DownloadJob }

func (d *fakeDownloader) EnqueuePlaylistImportItemWithID(_ context.Context, jobID, userID string, candidate download.SourceCandidate, importJobID string, importItemID int64, playlistID int64, playlistPosition int) (*download.DownloadJob, error) {
	job := &download.DownloadJob{ID: jobID, UserID: userID, URL: candidate.SourceURL, SourceType: candidate.Provider, SourceID: candidate.SourceID, Title: candidate.Title, PlaylistImportJobID: importJobID, PlaylistImportItemID: importItemID, PlaylistID: playlistID, PlaylistPosition: playlistPosition}
	d.jobs = append(d.jobs, job)
	return job, nil
}

type fakeSourceSelections struct {
	created        []*db.SourceSelectionDecision
	attachedTracks []int64
	candidates     []db.TrustedSourceSelectionCandidate
}

func (s *fakeSourceSelections) CreateTrustedSourceSelectionDecision(_ context.Context, userID uuid.UUID, origin string, candidate db.TrustedSourceSelectionCandidate, _ string) (*db.SourceSelectionDecision, error) {
	decision := &db.SourceSelectionDecision{ID: uuid.New(), UserID: userID, Origin: origin, SelectedCandidateID: candidate.CandidateID}
	s.created = append(s.created, decision)
	s.candidates = append(s.candidates, candidate)
	return decision, nil
}
func (s *fakeSourceSelections) AttachTrackForUser(_ context.Context, _ uuid.UUID, _ uuid.UUID, trackID int64) error {
	s.attachedTracks = append(s.attachedTracks, trackID)
	return nil
}

type fakeTrustedIngestion struct {
	persisted []*db.SourceSelectionDownload
	createErr error
}

func (s *fakeTrustedIngestion) CreateDownloadForDecision(_ context.Context, userID uuid.UUID, decision *db.SourceSelectionDecision, candidate download.SourceCandidate) (*db.SourceSelectionDownload, error) {
	if s.createErr != nil {
		return nil, s.createErr
	}
	persisted := &db.SourceSelectionDownload{Decision: decision, Job: &download.DownloadJob{ID: uuid.NewString(), UserID: userID.String(), Status: download.StatusQueued}, Candidate: candidate}
	s.persisted = append(s.persisted, persisted)
	return persisted, nil
}
func (s *fakeTrustedIngestion) EnqueueTrustedPlaylistDownload(ctx context.Context, persisted *db.SourceSelectionDownload, enqueuer db.SourceSelectionPlaylistDownloadEnqueuer, importJobID string, importItemID, playlistID int64, playlistPosition int) (*download.DownloadJob, error) {
	return enqueuer.EnqueuePlaylistImportItemWithID(ctx, persisted.Job.ID, persisted.Job.UserID, persisted.Candidate, importJobID, importItemID, playlistID, playlistPosition)
}

type fakeEnumerator struct {
	entries []Entry
	err     error
	calls   int
}

func (e *fakeEnumerator) Enumerate(_ context.Context, _ string, _ int) (PlaylistMetadata, []Entry, error) {
	e.calls++
	if e.err != nil {
		return PlaylistMetadata{}, nil, e.err
	}
	return PlaylistMetadata{Title: "Fixture"}, e.entries, nil
}

type fakeSourceAdapter struct {
	snapshot playlistsync.Snapshot
	err      error
	calls    int
	// beforeResolve runs at the start of Resolve so a test can assert what
	// local state exists at the moment the provider is contacted.
	beforeResolve func()
}

func (a *fakeSourceAdapter) Resolve(_ context.Context, _ string) (playlistsync.Snapshot, error) {
	a.calls++
	if a.beforeResolve != nil {
		a.beforeResolve()
	}
	return a.snapshot, a.err
}

type fakeSourceBindingStore struct {
	binding       *db.PlaylistSourceBinding
	entries       []db.ResolvedPlaylistSourceEntry
	sourceEntries []db.PlaylistSourceEntry
	err           error
	upsertErr     error
	loadErr       error
	calls         int
	upsertCalls   int
	loadCalls     int
}

func (s *fakeSourceBindingStore) UpsertBinding(_ context.Context, binding *db.PlaylistSourceBinding) error {
	s.upsertCalls++
	if s.upsertErr != nil {
		return s.upsertErr
	}
	copy := *binding
	s.binding = &copy
	return nil
}

func (s *fakeSourceBindingStore) ApplyResolvedMapping(_ context.Context, binding *db.PlaylistSourceBinding, entries []db.ResolvedPlaylistSourceEntry) error {
	s.calls++
	if binding != nil {
		copy := *binding
		s.binding = &copy
	}
	s.entries = append([]db.ResolvedPlaylistSourceEntry(nil), entries...)
	if s.err != nil {
		return s.err
	}
	s.sourceEntries = make([]db.PlaylistSourceEntry, 0, len(entries))
	for index, entry := range entries {
		s.sourceEntries = append(s.sourceEntries, db.PlaylistSourceEntry{
			ID:              int64(index + 1),
			ProviderEntryID: entry.ProviderEntryID,
			SourceURL:       entry.SourceURL,
			SourceOrder:     entry.SourceOrder,
		})
	}
	return s.err
}

func (s *fakeSourceBindingStore) LoadBinding(_ context.Context, _ uuid.UUID, _ int64) (*db.PlaylistSourceBinding, []db.PlaylistSourceEntry, error) {
	s.loadCalls++
	if s.loadErr != nil {
		return nil, nil, s.loadErr
	}
	entries := append([]db.PlaylistSourceEntry(nil), s.sourceEntries...)
	return s.binding, entries, nil
}
