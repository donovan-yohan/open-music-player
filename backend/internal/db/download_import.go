package db

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"errors"
	"fmt"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/download"
)

// ErrImportReplayMismatch is returned before adopting the attempt object.
var ErrImportReplayMismatch = errors.New("download job no longer matches its committed source")

type downloadImport struct {
	upload, job, owner uuid.UUID
	input              string
}

// WithDownloadImport separates the job's idempotency key from the rendition
// identity used across jobs. Never follow a queue-supplied result track ID.
func WithDownloadImport(upload uuid.UUID, job *download.DownloadJob) TrackOption {
	return func(t *Track) {
		id, _ := uuid.Parse(job.ID)
		owner, _ := uuid.Parse(job.UserID)
		t.importJob = &downloadImport{
			upload: upload, job: id, owner: owner,
			input: fmt.Sprintf("%q/%q/%q/%q", job.SourceType, job.URL, job.SourceID, job.CandidateID),
		}
	}
}

func (imp *downloadImport) renditionIdentity(digest string) string {
	return "rendition:" + uuid.NewSHA1(imp.upload, []byte(digest)).String()
}

// Pin both the requested input and the winning track's actual source (which
// can have another permalink). Mutable catalog tags are not evidence.
func (imp *downloadImport) binding(t *Track) []byte {
	revision := StoredPlaybackRevision(t.ID, t.StorageKey.String, t.StoredSourceSHA256, t.FileSizeBytes.Int64, uuid.Nil)
	if revision == "" || (t.IdentityHash != sharedIdentity(imp.upload) && t.IdentityHash != imp.renditionIdentity(t.StoredSourceSHA256)) {
		return nil
	}
	sum := sha256.Sum256([]byte(fmt.Sprintf("%s/%q/%q/%s", imp.input, t.SourceType.String, t.SourceURL.String, revision)))
	return sum[:]
}

func (imp *downloadImport) replay(ctx context.Context, tx *sql.Tx) (*Track, error) {
	if imp.job == uuid.Nil || imp.owner == uuid.Nil {
		return nil, nil // no durable queue identity: exact rendition only
	}
	// Serialize attempts even when they would take different rendition locks.
	if _, err := tx.ExecContext(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, "import:"+imp.job.String()); err != nil {
		return nil, fmt.Errorf("lock download import job: %w", err)
	}
	var owner uuid.UUID
	var binding []byte
	var identity string
	err := tx.QueryRowContext(ctx, `SELECT r.user_id, r.binding, t.identity_hash
		FROM download_import_receipts r JOIN tracks t ON t.id=r.track_id
		WHERE r.job_id=$1 FOR SHARE`, imp.job).Scan(&owner, &binding, &identity)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("read download import receipt: %w", err)
	}
	if owner != imp.owner || len(binding) != sha256.Size {
		return nil, ErrImportReplayMismatch
	}
	original, err := getByIdentityHash(ctx, tx, identity)
	if errors.Is(err, ErrTrackNotFound) || (err == nil && !bytes.Equal(binding, imp.binding(original))) {
		return nil, ErrImportReplayMismatch
	}
	if err != nil {
		return nil, fmt.Errorf("load committed import track: %w", err)
	}
	return original, nil
}

func (imp *downloadImport) record(ctx context.Context, tx *sql.Tx, winner *Track) error {
	if imp == nil || imp.job == uuid.Nil || imp.owner == uuid.Nil {
		return nil
	}
	binding := imp.binding(winner)
	if binding == nil {
		return ErrImportReplayMismatch
	}
	_, err := tx.ExecContext(ctx, `INSERT INTO download_import_receipts(job_id,user_id,track_id,binding)
		VALUES ($1,$2,$3,$4)`, imp.job, imp.owner, winner.ID, binding)
	if err != nil {
		return fmt.Errorf("record download import result: %w", err)
	}
	return nil
}
