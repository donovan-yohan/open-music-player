package api

import (
	"bytes"
	"context"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
)

// Hold only our own database. Observe actual server-side blocking, rather
// than racing a timer and hoping the writer reached the intended statement.
func (f *catalogFixture) blocked(ctx context.Context, pid int) {
	f.t.Helper()
	tick := time.NewTicker(10 * time.Millisecond)
	defer tick.Stop()
	for {
		var waiting bool
		if err := f.db.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND $1=ANY(pg_blocking_pids(pid)))`, pid).Scan(&waiting); err != nil {
			f.t.Fatal(err)
		}
		if waiting {
			return
		}
		select {
		case <-ctx.Done():
			f.t.Fatal("no blocked transaction")
		case <-tick.C:
		}
	}
}

func TestCatalogUnchangedSongDoesNotWaitForFullRefresh(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	row := catalogSong(uuid.NewString(), "Unchanged")
	other := catalogSong(uuid.NewString(), "Changed")
	f.importRows(0, 1, row, other)
	a := f.grant(row, true)
	other.Title = "Edited"
	f.mustExec(`CREATE FUNCTION pause_publication() RETURNS TRIGGER AS $$ BEGIN PERFORM pg_advisory_xact_lock(8704001); RETURN NEW; END; $$ LANGUAGE plpgsql;
 CREATE TRIGGER before_watermark BEFORE UPDATE ON catalog_publication FOR EACH ROW EXECUTE FUNCTION pause_publication()`)
	tx, err := f.db.BeginTx(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	var pid int
	if err = tx.QueryRowContext(ctx, `SELECT pg_backend_pid() FROM pg_advisory_xact_lock(8704001)`).Scan(&pid); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() {
		_, err := f.repo.Import(ctx, bytes.NewReader(catalogtest.Feed(0, 2, row, other)), 1)
		done <- err
	}()
	f.blocked(ctx, pid)
	limited, release := context.WithTimeout(ctx, 1500*time.Millisecond)
	_, err = f.repo.Save(limited, f.account, row.MBID, catalog.Save{SourceID: a.SourceID}, a)
	release()
	if err != nil {
		t.Errorf("unmodified Keep blocked by publication: %v", err)
	}
	if err = tx.Commit(); err != nil {
		t.Fatal(err)
	}
	if err = <-done; err != nil {
		t.Fatal(err)
	}
}

func TestCatalogKeepWaitDoesNotOccupyStreamSlots(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	row := catalogSong(uuid.NewString(), "Pause four saves")
	f.importRows(0, 1, row)
	a := f.grant(row, true)
	path := "catalog/recordings/" + row.MBID + "/"
	tx, err := f.db.BeginTx(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	var pid int
	if err = tx.QueryRowContext(ctx, `SELECT pg_backend_pid() FROM catalog_grants WHERE source_id=$1 FOR UPDATE`, a.SourceID).Scan(&pid); err != nil {
		t.Fatal(err)
	}
	all := cap(f.router.catalog.transfers)
	done := make(chan int, all)
	for i := range all {
		user := seedMixUser(t, f.db, uuid.NewString()+"@example.test")
		go func() { done <- f.send(user, path+"save", catalog.Save{SourceID: a.SourceID}).Code }()
		if i == 0 {
			f.blocked(ctx, pid)
		}
	}
	tick := time.NewTicker(time.Millisecond * 10)
	defer tick.Stop()
	for {
		var waiting int
		if err := f.db.QueryRowContext(ctx, `SELECT count(*) FROM pg_stat_activity WHERE datname=current_database() AND wait_event_type='Lock' AND query LIKE 'SELECT COALESCE(track_id%catalog_grants%FOR UPDATE%'`).Scan(&waiting); err != nil {
			t.Fatal(err)
		}
		if waiting == all {
			break
		}
		select {
		case <-ctx.Done():
			t.Fatal("saves never reached grant lock")
		case code := <-done:
			t.Fatalf("save replied before grant lock: %d", code)
		case <-tick.C:
		}
	}
	if w := f.send(f.account, path+"stream?sourceId="+a.SourceID, nil); w.Code != 200 {
		t.Errorf("waiting saves starved audio: %d", w.Code)
	}
	if err = tx.Commit(); err != nil {
		t.Fatal(err)
	}
	for range all {
		if status := <-done; status != 200 {
			t.Errorf("save failed: %d", status)
		}
	}
}

func TestCatalogWithdrawalCatchesInFlightReservation(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	song := catalogSong(uuid.NewString(), "Same ID later")
	f.importRows(0, 1, song)
	template := f.grant(song, true)
	tx, err := f.db.BeginTx(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	var pid int
	if err = tx.QueryRowContext(ctx, `SELECT pg_backend_pid() FROM catalog_entries WHERE kind='song' AND mbid=$1 FOR SHARE`, song.MBID).Scan(&pid); err != nil {
		t.Fatal(err)
	}
	// Mirror an uncommitted reservation with the same row lock as ReserveAudio.
	id := uuid.NewString()
	if _, err = tx.ExecContext(ctx, `INSERT INTO catalog_grants(source_id,recording_id,storage_key,source_file_hash,file_size_bytes,sample_rate,frames,rights_ref,can_save,expires_at)
 SELECT $1,recording_id,'catalog-audio/v1/'||$1::uuid::text||'.mp3',source_file_hash,file_size_bytes,sample_rate,frames,rights_ref,can_save,expires_at FROM catalog_grants WHERE source_id=$2`, id, template.SourceID); err != nil {
		t.Fatal(err)
	}
	tomb := catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: song.MBID}, Deleted: true}
	done := make(chan error, 1)
	go func() { _, err := f.repo.Import(ctx, bytes.NewReader(catalogtest.Feed(1, 2, tomb)), 0); done <- err }()
	f.blocked(ctx, pid)
	if err = tx.Commit(); err != nil {
		t.Fatal(err)
	}
	if err = <-done; err != nil {
		t.Fatal(err)
	}
	f.importRows(2, 3, song)
	f.count("catalog_grants WHERE revoked_at IS NOT NULL", 2)
}
