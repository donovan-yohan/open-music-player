package db

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/storage"
)

// Sharing is opt-in. A normal download still works without any connected
// origin. Neither a matching Library title nor a user's URL is a receipt.
func (r *TrackRepository) SharedDownloadsEnabled(ctx context.Context, provider string) (bool, error) {
	var ok bool
	err := r.db.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM radio_origins
 WHERE provider=$1 AND enabled AND expires_at>clock_timestamp())`, provider).Scan(&ok)
	if err != nil {
		return false, fmt.Errorf("check active radio origin: %w", err)
	}
	return ok, nil
}

// ClaimDownload is shared across workers and processes. Reserve a fresh key
// before the only PUT. A waiter can leave independently, and a crashed writer
// loses its key, never grants another writer permission to overwrite it.
// No connection or database lock is held while the provider or store runs.
func (r *TrackRepository) ClaimDownload(ctx context.Context, upload uuid.UUID) (catalog.Download, bool, error) {
	var empty catalog.Download
	if upload == uuid.Nil {
		return empty, false, catalog.ErrInvalid
	}
	key := storage.NewDownloadSourceKey("mp3")
	for {
		var d catalog.Download
		err := r.db.QueryRowContext(ctx, `INSERT INTO song_downloads(storage_key,upload_id,hold_until)
 VALUES ($1,$2,now()+interval '11 minutes') ON CONFLICT (upload_id) DO NOTHING RETURNING storage_key`, key, upload).Scan(&d.Key)
		if err == nil {
			return d, true, nil
		}
		if !errors.Is(err, sql.ErrNoRows) {
			return empty, false, fmt.Errorf("reserve download key: %w", err)
		}
		err = r.db.QueryRowContext(ctx, `UPDATE song_downloads SET hold_until=now()+interval '1 minute'
 WHERE upload_id=$1 AND source_file_hash IS NOT NULL
 RETURNING storage_key,source_file_hash,file_size_bytes,sample_rate,frames,bitrate_kbps,
 COALESCE(lyric_proof_hash,''),COALESCE(lyric_stream_ms,0)`, upload).
			Scan(&d.Key, &d.SHA256, &d.Size, &d.Rate, &d.Frames, &d.BitrateKbps, &d.LyricProofHash, &d.LyricStreamMS)
		if err == nil {
			return d, false, nil
		}
		if !errors.Is(err, sql.ErrNoRows) {
			return empty, false, fmt.Errorf("hold completed download: %w", err)
		}
		if _, err = r.db.ExecContext(ctx, `UPDATE song_downloads SET upload_id=NULL
 WHERE upload_id=$1 AND source_file_hash IS NULL AND hold_until<=clock_timestamp()`, upload); err != nil {
			return empty, false, fmt.Errorf("expire stalled download claim: %w", err)
		}
		select {
		case <-ctx.Done():
			return empty, false, fmt.Errorf("wait for download claim: %w", ctx.Err())
		case <-time.After(100 * time.Millisecond):
		}
	}
}

// Count a single temporary object, even while it is being written or
// between the download and its Radio grant. A durable track takes it out
// of the temporary budget. Legacy/operator grants have no download row.
const radioCacheBytes = `((SELECT COALESCE(sum(d.file_size_bytes),0) FROM song_downloads d
 WHERE d.file_size_bytes IS NOT NULL AND NOT EXISTS(SELECT 1 FROM tracks t WHERE t.storage_key=d.storage_key))
 + (SELECT COALESCE(sum(g.file_size_bytes),0) FROM catalog_grants g JOIN radio_media m USING(source_id)
 WHERE g.track_id IS NULL AND g.storage_key LIKE 'catalog-audio/%'))`

func reserveRadioSpace(ctx context.Context, tx *sql.Tx, bytes int64) error {
	// Serialize only the decision and publication, never the upload.
	if _, err := tx.ExecContext(ctx, `SELECT pg_advisory_xact_lock(hashtextextended('soundq:radio:publish',0))`); err != nil {
		return fmt.Errorf("lock radio cache budget: %w", err)
	}
	if bytes == 0 {
		return nil // No new temporary allocation.
	}
	var room bool
	if err := tx.QueryRowContext(ctx, `SELECT `+radioCacheBytes+`+$1<=10000000000`, bytes).Scan(&room); err != nil {
		return fmt.Errorf("read radio cache usage: %w", err)
	}
	if !room {
		return catalog.ErrUnavailable
	}
	return nil
}

// BeginDownloadPut is one way. Only this attempt may send the bytes. A
// crash from here until acknowledgement leaves the key quarantined and
// charged, not eligible for a time-based delete or another PUT.
func (r *TrackRepository) BeginDownloadPut(ctx context.Context, d catalog.Download) error {
	return r.beginDownloadPut(ctx, d, d.Size)
}

// BeginImportPut preserves the upload claim even when temporary space is
// full. Pending bytes still count against lookahead. They are not reusable
// until the verified receipt and the durable track commit together.
func (r *TrackRepository) BeginImportPut(ctx context.Context, d catalog.Download) error {
	return r.beginDownloadPut(ctx, d, 0)
}

func (r *TrackRepository) beginDownloadPut(ctx context.Context, d catalog.Download, temporary int64) error {
	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("begin download put: %w", err)
	}
	defer tx.Rollback()
	if err = reserveRadioSpace(ctx, tx, temporary); err != nil {
		return fmt.Errorf("reserve download space: %w", err)
	}
	var key string
	err = tx.QueryRowContext(ctx, `UPDATE song_downloads SET file_size_bytes=$2,put_pending=true
 WHERE storage_key=$1 AND upload_id IS NOT NULL AND file_size_bytes IS NULL AND hold_until>clock_timestamp()
 RETURNING storage_key`, d.Key, d.Size).Scan(&key)
	if err != nil {
		return fmt.Errorf("mark download put pending: %w", err)
	}
	if err = tx.Commit(); err != nil {
		return fmt.Errorf("commit download put reservation: %w", err)
	}
	return nil
}

// AbandonDownload never erases a successfully committed receipt, including
// when its acknowledgement was lost. A possible in-flight PUT stays charged.
func (r *TrackRepository) AbandonDownload(ctx context.Context, key string, attempted, acknowledged bool) error {
	if !attempted {
		_, err := r.db.ExecContext(ctx, `DELETE FROM song_downloads WHERE storage_key=$1 AND source_file_hash IS NULL`, key)
		if err != nil {
			return fmt.Errorf("release unused download key: %w", err)
		}
		return nil
	}
	_, err := r.db.ExecContext(ctx, `UPDATE song_downloads SET upload_id=NULL,put_pending=NOT $2
 WHERE storage_key=$1 AND source_file_hash IS NULL`, key, acknowledged)
	if err != nil {
		return fmt.Errorf("quarantine attempted download: %w", err)
	}
	return nil
}

func (r *TrackRepository) CompleteDownload(ctx context.Context, d catalog.Download) error {
	_, err := completeDownload(ctx, r.db, d)
	return err
}

func completeDownload(ctx context.Context, q trackQueryRower, d catalog.Download) (uuid.UUID, error) {
	var upload uuid.UUID
	err := q.QueryRowContext(ctx, `UPDATE song_downloads SET source_file_hash=$2,put_pending=false,
 sample_rate=$4,frames=$5,bitrate_kbps=$6,lyric_proof_hash=NULLIF($7::text,''),lyric_stream_ms=NULLIF($8::integer,0),
 hold_until=now()+interval '1 minute'
 WHERE storage_key=$1 AND upload_id IS NOT NULL AND put_pending AND file_size_bytes=$3 AND hold_until>clock_timestamp()
 RETURNING upload_id`, d.Key, d.SHA256, d.Size, d.Rate, d.Frames, d.BitrateKbps, d.LyricProofHash, d.LyricStreamMS).Scan(&upload)
	if err != nil {
		return uuid.Nil, fmt.Errorf("complete download receipt: %w", err)
	}
	return upload, nil
}

// Take the same row lock as retirement before a new durable reference. Even a
// paused consumer resuming after the hold has expired cannot adopt a dead key.
// Use the upload identity from that row, never the caller's display metadata.
func bindDownload(ctx context.Context, tx *sql.Tx, track *Track) error {
	var upload uuid.UUID
	var err error
	if d := track.pendingImport; d != nil {
		if d.Key != track.StorageKey.String || d.SHA256 != track.StoredSourceSHA256 || d.Size != track.FileSizeBytes.Int64 {
			return catalog.ErrChanged
		}
		upload, err = completeDownload(ctx, tx, *d)
	} else {
		err = tx.QueryRowContext(ctx, `SELECT upload_id FROM song_downloads WHERE storage_key=$1 AND source_file_hash=$2
 AND file_size_bytes=$3 AND upload_id IS NOT NULL FOR SHARE`, track.StorageKey.String, track.StoredSourceSHA256, track.FileSizeBytes.Int64).Scan(&upload)
	}
	if err != nil {
		return fmt.Errorf("bind download to track: %w", err)
	}
	track.IdentityHash = sharedIdentity(upload)
	return nil
}

func sharedIdentity(upload uuid.UUID) string { return "download:" + upload.String() }

// Releasing a Radio grant is not authority to delete its download. An ordinary
// import can own the same object, and a Keep can commit while the sweep waits.
const unusedDownload = `NOT EXISTS(SELECT 1 FROM tracks t WHERE t.storage_key=d.storage_key)
 AND NOT EXISTS(SELECT 1 FROM catalog_grants g WHERE g.storage_key=d.storage_key)`

func (p *RadioPool) retireDownload(ctx context.Context) error {
	tx, err := p.db.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("begin download retirement: %w", err)
	}
	defer tx.Rollback()
	var key string
	err = tx.QueryRowContext(ctx, `SELECT storage_key FROM song_downloads d WHERE NOT put_pending AND file_size_bytes IS NOT NULL AND hold_until<=now() AND `+unusedDownload+`
 ORDER BY hold_until LIMIT 1 FOR UPDATE OF d SKIP LOCKED`).Scan(&key)
	if err != nil {
		return fmt.Errorf("select unused download: %w", err)
	}
	if !storage.IsDownloadSourceKey(key) {
		return catalog.ErrInvalid
	}
	// A fresh statement after the lock sees an adoption that committed while
	// selecting the candidate. Withdraw the reference before doing object I/O.
	err = tx.QueryRowContext(ctx, `UPDATE song_downloads d SET upload_id=NULL,hold_until=now()+interval '10 minutes'
 WHERE storage_key=$1 AND `+unusedDownload+` RETURNING storage_key`, key).Scan(&key)
	if err != nil {
		return fmt.Errorf("withdraw unused download: %w", err)
	}
	if err = tx.Commit(); err != nil {
		return fmt.Errorf("commit download retirement: %w", err)
	}
	if err = p.store.DeleteObject(ctx, key); err != nil {
		return fmt.Errorf("delete retired download object: %w", err)
	}
	_, err = p.db.ExecContext(ctx, `DELETE FROM song_downloads WHERE storage_key=$1 AND upload_id IS NULL`, key)
	if err != nil {
		return fmt.Errorf("remove retired download receipt: %w", err)
	}
	return nil
}
