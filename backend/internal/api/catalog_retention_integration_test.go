package api

import (
	"context"
	"fmt"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/db"
)

// Old servers reinstall these two private-track guards at startup. Neither
// function knows about the catalog. Its grants must survive a binary rollback.
const predecessorTrackGuards = `
CREATE OR REPLACE FUNCTION enforce_user_library_visible_track() RETURNS TRIGGER AS $$
BEGIN
    IF NOT EXISTS(SELECT FROM tracks WHERE id=NEW.track_id AND
        (private_owner_id IS NULL OR private_owner_id=NEW.user_id) FOR KEY SHARE) THEN
        RAISE EXCEPTION 'library track not found';
    END IF;
    RETURN NULL;
END; $$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS trg_tracks_private_custody ON tracks;
CREATE TRIGGER trg_tracks_private_custody AFTER UPDATE ON tracks FOR EACH ROW
    WHEN (OLD.private_owner_id IS NOT NULL OR NEW.private_owner_id IS NOT NULL)
    EXECUTE FUNCTION enforce_tracks_private_custody();`

func TestCatalogRetentionSurvivesPredecessorRestart(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	row := catalogSong(uuid.NewString(), "Rollback")
	f.importRows(0, 1, row)
	grant := f.grant(row, true)
	var receipt catalog.Receipt
	f.request(f.account, "recordings/"+row.MBID+"/save", catalog.Save{SourceID: grant.SourceID}, 200, &receipt)
	if err := f.repo.Revoke(t.Context(), row.MBID, grant.SourceID); err != nil {
		t.Fatal(err)
	}
	f.mustExec(predecessorTrackGuards)
	shared := f.owned(catalogSong(uuid.NewString(), "Shared"))
	f.mustExec(`INSERT INTO user_library(user_id,track_id) VALUES($1,$2)`, f.other, shared)
	if _, err := f.db.Exec(`INSERT INTO user_library(user_id,track_id) VALUES($1,$2)`, f.other, receipt.TrackID); err == nil {
		t.Error("older numeric Add retained a revoked copy")
	}
	if _, err := f.db.Exec(`UPDATE tracks SET source_type='local' WHERE id=$1`, receipt.TrackID); err == nil {
		t.Error("older shared editor could remove catalog ownership")
	}
	f.count(`user_library WHERE track_id=$1 AND user_id=$2`, 1, receipt.TrackID, f.account)
	f.count(`user_library WHERE track_id=$1 AND user_id=$2`, 0, receipt.TrackID, f.other)
}

func TestCatalogFirstMigrationYieldsToTrackWriter(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	shared := f.owned(catalogSong(uuid.NewString(), "Upgrade"))
	f.mustExec(predecessorTrackGuards + `
		DROP TRIGGER IF EXISTS trg_user_library_catalog ON user_library;
		ALTER TABLE user_library DROP COLUMN catalog_source_id;`)
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	writer, err := f.db.BeginTx(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = writer.ExecContext(ctx, `SELECT id FROM tracks WHERE id=$1 FOR UPDATE`, shared); err != nil {
		_ = writer.Rollback()
		t.Fatal(err)
	}
	result := make(chan error, 1)
	go func() { result <- f.db.Migrate() }()
	defer func() {
		_ = writer.Rollback()
		select {
		case err := <-result:
			if err != nil {
				t.Errorf("migration failed: %v", err)
			}
		case <-ctx.Done():
			t.Error("migration did not settle")
		}
	}()
	// Wait for the migration's first lock attempt, not an arbitrary delay.
	for {
		var blocked bool
		err = f.db.QueryRowContext(ctx, `SELECT EXISTS (SELECT FROM pg_stat_activity
			WHERE datname=current_database() AND state='active' AND pid<>pg_backend_pid()
			AND (wait_event='PgSleep' OR wait_event_type='Lock'))`).Scan(&blocked)
		if err != nil {
			t.Fatal(err)
		}
		if blocked {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if _, err = writer.ExecContext(ctx, `LOCK TABLE user_library IN ROW EXCLUSIVE MODE NOWAIT`); err != nil {
		t.Fatal("migration took the Library lock while the writer held tracks: ", err)
	}
	if _, err = writer.ExecContext(ctx, `INSERT INTO user_library(user_id,track_id) VALUES($1,$2)`, f.other, shared); err != nil {
		t.Fatal(err)
	}
	if err = writer.Commit(); err != nil {
		t.Fatal(err)
	}
}

func TestCatalogKeepIsTheOnlyNewMembershipPath(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	ctx := context.Background()
	lib, tracks := db.NewLibraryRepository(f.db), db.NewTrackRepository(f.db)
	for i, tc := range []string{"live", "rejected", "revoked", "expired", "withdrawn"} {
		row := catalogSong(uuid.NewString(), "Custody"+tc)
		seq := int64(i + 1)
		f.importRows(seq-1, seq, row)
		a := f.grant(row, true)
		path := "recordings/" + row.MBID + "/"
		var receipt catalog.Receipt
		f.request(f.account, path+"save", catalog.Save{SourceID: a.SourceID}, 200, &receipt)
		id := receipt.TrackID
		switch tc {
		case "rejected":
			f.request(f.other, path+"sources", nil, 200, nil)
			f.request(f.other, path+"reject", map[string]string{"sourceId": a.SourceID}, 200, nil)
		case "revoked":
			if err := f.repo.Revoke(ctx, row.MBID, a.SourceID); err != nil {
				t.Fatal(err)
			}
		case "expired":
			f.mustExec(`UPDATE catalog_grants SET expires_at=now()-interval '1 hour' WHERE source_id=$1`, a.SourceID)
		case "withdrawn":
			f.importRows(seq, seq+1, catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: row.MBID}, Deleted: true})
		}
		t.Run(tc, func(t *testing.T) {
			n, _, err := tracks.SearchRecordings(ctx, row.Title, 10, 0)
			if err != nil {
				t.Fatal(err)
			}
			for _, c := range n {
				if c.ID == id {
					t.Error("a retained track leaked into generic search")
				}
			}
			list, _, err := tracks.ResolveCatalogRecording(ctx, uuid.MustParse(row.MBID), f.other)
			if err != nil || len(list) != 0 {
				t.Errorf("generic resolution offered a grant-bound track: %v %v", list, err)
			}
			legacy := fmt.Sprintf("library/tracks/%d", id)
			if w := f.send(f.other, legacy, "{}"); w.Code != 404 {
				t.Errorf("ordinary add returned %d, want 404", w.Code)
			}
			if w := f.send(f.other, "catalog/"+path+"membership", map[string]int64{"trackId": id}); w.Code != 404 {
				t.Errorf("generic catalog membership returned %d, want 404", w.Code)
			}
			if _, err := f.db.Exec(`INSERT INTO user_library(user_id,track_id) VALUES($1,$2) ON CONFLICT DO NOTHING`, f.other, id); err == nil {
				t.Error("unbound writer admitted")
			}
			if _, err := f.db.Exec(`UPDATE user_library SET user_id=$1 WHERE track_id=$2 AND user_id=$3`, f.other, id, f.account); err == nil {
				t.Error("transferred a retained membership")
			}
			if owned, err := lib.IsTrackInLibrary(ctx, f.account, id); err != nil || !owned {
				t.Error("earlier Keep must survive withdrawal")
			}
			if owned, err := lib.IsTrackInLibrary(ctx, f.other, id); err != nil || owned {
				t.Error("new membership available without Keep")
			}
			if tc == "live" {
				if w := f.send(f.other, "catalog/"+path+"save", catalog.Save{SourceID: a.SourceID}); w.Code != 200 {
					t.Errorf("authorized second keep failed: %d", w.Code)
				}
				if err := lib.RemoveTrackFromLibrary(ctx, f.other, id); err != nil {
					t.Fatal(err)
				}
				if w := f.send(f.other, legacy, "{}"); w.Code != 404 {
					t.Error("removed membership reused a receipt")
				}
			} else if w := f.send(f.other, "catalog/"+path+"save", catalog.Save{SourceID: a.SourceID}); w.Code != 404 {
				t.Errorf("unexpected grant result %d", w.Code)
			}
		})
	}
	shared := f.owned(catalogSong(uuid.NewString(), "Ordinary"))
	if w := f.send(f.other, fmt.Sprintf("library/tracks/%d", shared), "{}"); w.Code != 201 {
		t.Fatalf("ordinary track no longer addable: %d", w.Code)
	}
}

func TestCatalogKeptIdentityIsImmutable(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	row := catalogSong(uuid.NewString(), "Permanent")
	f.importRows(0, 1, row)
	a := f.grant(row, true)
	path := "recordings/" + row.MBID + "/"
	var receipt catalog.Receipt
	f.request(f.account, path+"save", catalog.Save{SourceID: a.SourceID}, 200, &receipt)
	id := receipt.TrackID
	for op, body := range map[string]any{
		"confirm-match": map[string]string{"recordingMbid": uuid.NewString()},
		"link-mb":       map[string]string{"mb_recording_id": uuid.NewString()},
		"match":         map[string]any{},
	} {
		if w := f.send(f.account, fmt.Sprintf("tracks/%d/%s", id, op), body); w.Code != 409 {
			t.Errorf("%s returned %d; expected immutable copy refusal before network", op, w.Code)
		}
	}
	for _, change := range []string{"duration_ms=2000", "mb_verified=false", "mb_recording_id=NULL", "storage_key='another'", "source_type='local'", "title='other'", "source_file_hash='another'"} {
		if _, err := f.db.Exec(`UPDATE tracks SET `+change+` WHERE id=$1`, id); err == nil {
			t.Errorf("altered kept recording: %s", change)
		}
	}
	f.request(f.other, path+"stream?sourceId="+a.SourceID, nil, 200, nil)
}

func TestCatalogNoContradictoryKeepOrDuplicateAdd(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	row := catalogSong(uuid.NewString(), "Custodial")
	f.importRows(0, 1, row)
	a := f.grant(row, true)
	id1, id2 := f.owned(row), f.owned(row)
	pl := f.playlist(id1, id2)
	path := "recordings/" + row.MBID + "/"
	var set catalog.Sources
	f.request(f.account, path+"sources", nil, 200, &set)
	if set.Recording.CanSave || len(set.Sources) != 3 || set.Sources[2].CanSave {
		t.Errorf("offered Keep despite conflicting owned copy: %+v", set)
	}
	var page catalog.Page
	f.request(f.account, "search?q=custodial", nil, 200, &page)
	if len(page.Results) != 1 || page.Results[0].CanSave {
		t.Errorf("offered conflicting Keep via search")
	}
	f.request(f.account, path+"save", catalog.Save{SourceID: a.SourceID}, 409, nil)
	var receipt catalog.Receipt
	f.request(f.account, path+"save", catalog.Save{TrackID: id2, PlaylistID: pl}, 200, &receipt)
	if receipt.TrackID != id2 || receipt.Added || receipt.Saved {
		t.Fatal(receipt)
	}
	f.count("playlist_tracks", 2)
}
