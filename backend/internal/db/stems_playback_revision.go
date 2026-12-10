package db

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"errors"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/lib/pq"
)

var (
	ErrStemsPlaybackRevisionMismatch = errors.New("stored playback revision mismatch")
	ErrStemsPublicationChanged       = errors.New("stem publication snapshot withdrawn")
	ErrStemsPlaybackPublicationBusy  = errors.New("stem playback publication reads at capacity")
)

// Allow two overlapping playback reads (one per deck) without allowing this
// route's storage latency to pin an unbounded share of the shared SQL pool.
const maxStemsPlaybackPublications = 2

// StemsPlaybackPublication is an owned row and its canonical stored source in
// one database snapshot. It says nothing about sample origin or playback.
type StemsPlaybackPublication struct {
	Row        TrackStems
	StorageKey string
	SourceHash string
	Size       int64
	Revision   string
	Marker     string
}

const ownedStemsPublication = `
	FROM tracks t
	JOIN user_library ul ON ul.track_id = t.id
	JOIN track_stems s ON s.track_id = t.id
	WHERE ul.user_id = $1 AND t.id = $2
	  AND (t.private_owner_id IS NULL OR t.private_owner_id = $1)
	  AND s.channel_set = $3 AND s.stem_model_version = $4`

// WithStemsPlaybackPublication lets prepare buffer a candidate response after
// coherent admission. It must not expose evidence or URLs; only a successful
// return authorizes sending the buffered result. An optional afterCommit only
// mints from admitted immutable descriptors. The successful lock+commit is
// the authorization instant; later changes do not revoke already issued URLs.
// Both callbacks retain the same deadline and permit. Do not retry stale reads.
func (r *TrackStemsRepository) WithStemsPlaybackPublication(ctx context.Context, userID uuid.UUID, trackID int64, identity StemsIdentity, revision string, prepare func(context.Context, StemsPlaybackPublication) error, afterCommit func(context.Context) error) error {
	if err := identity.validate(); err != nil {
		return err
	}
	select {
	case r.playbackPublications <- struct{}{}:
		defer func() { <-r.playbackPublications }()
	default:
		return ErrStemsPlaybackPublicationBusy
	}
	// Budget the context-aware work including pool checkout, storage reads
	// and the final row locks. No row locks during storage IO.
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	conn, err := r.db.Conn(ctx)
	if err != nil {
		return err
	}
	// On cancellation database/sql may already be rolling back when
	// Tx.Rollback returns ErrTxDone. Conn.Close waits for the transaction
	// to finish before we return the permit.
	defer conn.Close()
	tx, err := conn.BeginTx(ctx, &sql.TxOptions{Isolation: sql.LevelRepeatableRead})
	if err != nil {
		return err
	}
	defer tx.Rollback()
	args := []any{userID, trackID, identity.ChannelSet, identity.StemModelVersion}
	var snapshot StemsPlaybackPublication
	var rowID int64
	var private bool
	var tupleIdentity string
	err = tx.QueryRowContext(ctx, `SELECT s.id, COALESCE(t.storage_key, ''), t.source_file_hash,
		COALESCE(t.file_size_bytes, 0), t.private_owner_id IS NOT NULL,
		ul.xmin::text || ':' || ul.ctid::text || ':' || s.xmin::text || ':' || s.ctid::text`+ownedStemsPublication, args...).
		Scan(&rowID, &snapshot.StorageKey, &snapshot.SourceHash, &snapshot.Size, &private, &tupleIdentity)
	if errors.Is(err, sql.ErrNoRows) {
		return ErrTrackNotFound
	}
	if err != nil {
		return err
	}
	owner := uuid.Nil
	if private {
		owner = userID // the same statement proved private ownership
	}
	snapshot.Revision = StoredPlaybackRevision(trackID, snapshot.StorageKey, snapshot.SourceHash, snapshot.Size, owner)
	if snapshot.Revision == "" || snapshot.Revision != revision {
		return ErrStemsPlaybackRevisionMismatch
	}
	err = scanTrackStems(tx.QueryRowContext(ctx, `SELECT `+trackStemsColumns+` FROM track_stems WHERE id = $1`, rowID), &snapshot.Row)
	if err != nil {
		return err
	}
	// An opaque comparison token, not a grant. Bind the owner's exact joined
	// tuples and worker attempt as well as every byte of the stored manifest
	// (including role descriptors, producer pins and measured landmarks).
	h := sha256.New()
	fmt.Fprintf(h, "observed-members-v1\x00%s\x00%s\x00%s\x00%d\x00%s\x00", userID, revision, tupleIdentity, rowID, snapshot.Row.AttemptID)
	h.Write(snapshot.Row.PublishedManifestJSON)
	snapshot.Marker = fmt.Sprintf("%x", h.Sum(nil))
	if err := prepare(ctx, snapshot); err != nil {
		return err
	}
	// In PostgreSQL REPEATABLE READ, locking a snapshot tuple that another
	// transaction updated/deleted since the snapshot fails with 40001. Lock
	// EVERY participating row, not just its key or logical values: deleting
	// and recreating membership or restoring equal source/manifest fields
	// cannot make those original tuples lockable again. If the lock wins,
	// conflicting writers cannot change this evidence until commit.
	var lockedID int64
	err = tx.QueryRowContext(ctx, `SELECT s.id`+ownedStemsPublication+` FOR SHARE OF t, ul, s`, args...).Scan(&lockedID)
	if err != nil {
		return stemsPublicationFenceError(err)
	}
	if lockedID != rowID {
		return ErrStemsPublicationChanged
	}
	if err := stemsPublicationFenceError(tx.Commit()); err != nil {
		return err
	}
	if afterCommit != nil {
		if err := ctx.Err(); err != nil {
			return err
		}
		return afterCommit(ctx)
	}
	return nil
}

func stemsPublicationFenceError(err error) error {
	var pg *pq.Error
	if errors.Is(err, sql.ErrNoRows) || (errors.As(err, &pg) && (pg.Code == "40001" || pg.Code == "40P01")) {
		return ErrStemsPublicationChanged
	}
	return err
}
