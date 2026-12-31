package db

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"errors"
	"fmt"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
)

// Save pins the exact reviewed object. The first Keep creates its shared track;
// only the requesting account gains membership. Playlist admission, membership
// and the last grant check have one commit point, with no object I/O under lock.
func (r *CatalogRepository) Save(ctx context.Context, user uuid.UUID, mbid string, choice catalog.Save, checked catalog.Audio) (catalog.Receipt, error) {
	var zero catalog.Receipt
	owned := choice.SourceID == ""
	if user == uuid.Nil || !catalog.ValidID(mbid) || choice.PlaylistID < 0 ||
		(choice.Like && (owned || choice.PlaylistID != 0)) ||
		(owned && (choice.TrackID <= 0 || choice.PlaylistID == 0)) || (!owned && (choice.TrackID != 0 || !catalog.ValidID(choice.SourceID) || !checked.CanSave || checked.RecordingID != mbid || checked.SourceID != choice.SourceID)) {
		return zero, catalog.ErrInvalid
	}
	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return zero, err
	}
	defer tx.Rollback()
	if err = lockCatalogChoice(ctx, tx, user, mbid); err != nil {
		return zero, err
	}
	// A new Keep needs a current edition. An owned playlist addition is
	// authorized by the exact Library membership locked below instead.
	var marker int
	if !owned {
		err = tx.QueryRowContext(ctx, `SELECT 1 `+offeredRecording+` AND m.source_id=$3 FOR SHARE OF m,o,p`, user, mbid, choice.SourceID).Scan(&marker)
		if errors.Is(err, sql.ErrNoRows) {
			err = tx.QueryRowContext(ctx, `SELECT 1 FROM catalog_entries WHERE kind='song' AND mbid=$1 FOR SHARE`, mbid).Scan(&marker)
		}
		if errors.Is(err, sql.ErrNoRows) {
			return zero, catalog.ErrNotFound
		}
		if err != nil {
			return zero, err
		}
	}
	if choice.PlaylistID != 0 {
		pub, err := lockPlaylistVisibility(ctx, tx, choice.PlaylistID)
		if errors.Is(err, ErrPlaylistNotFound) || pub {
			return zero, catalog.ErrNotFound
		}
		if err != nil {
			return zero, err
		}
		var isOwner bool
		if err = tx.QueryRowContext(ctx, `SELECT user_id=$2 FROM playlists WHERE id=$1`, choice.PlaylistID, user).Scan(&isOwner); err != nil {
			return zero, err
		}
		if !isOwner {
			return zero, catalog.ErrNotFound
		}
	}
	receipt := catalog.Receipt{MBID: mbid, TrackID: choice.TrackID, PlaylistID: choice.PlaylistID}
	if owned {
		err = tx.QueryRowContext(ctx, `SELECT 1 FROM user_library l JOIN tracks t ON t.id=l.track_id
  WHERE l.user_id=$1 AND l.track_id=$2 AND t.mb_verified AND t.mb_recording_id=$3 AND t.private_owner_id IS NULL FOR SHARE OF t,l`, user, choice.TrackID, mbid).Scan(&marker)
		if errors.Is(err, sql.ErrNoRows) {
			return zero, catalog.ErrNotFound
		}
		if err != nil {
			return zero, err
		}
	} else {
		receipt.TrackID, err = pinCatalogTrack(ctx, tx, user, checked)
		if err != nil {
			return zero, err
		}
		var duplicate bool
		err = tx.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM user_library l JOIN tracks t ON t.id=l.track_id WHERE l.user_id=$1 AND t.id<>$2 AND t.mb_verified AND t.mb_recording_id=$3 AND t.private_owner_id IS NULL)`, user, receipt.TrackID, mbid).Scan(&duplicate)
		if err != nil {
			return zero, err
		}
		if duplicate {
			return zero, catalog.ErrChanged
		}
		res, err := tx.ExecContext(ctx, `INSERT INTO user_library(user_id,track_id,catalog_source_id) VALUES($1,$2,$3) ON CONFLICT DO NOTHING`, user, receipt.TrackID, checked.SourceID)
		if err != nil {
			return zero, err
		}
		n, err := res.RowsAffected()
		if err != nil {
			return zero, err
		}
		receipt.Saved = n == 1
		if !receipt.Saved {
			err = tx.QueryRowContext(ctx, `SELECT 1 FROM user_library WHERE user_id=$1 AND track_id=$2 FOR SHARE`, user, receipt.TrackID).Scan(&marker)
			if errors.Is(err, sql.ErrNoRows) {
				return zero, catalog.ErrChanged
			}
			if err != nil {
				return zero, err
			}
		}
	}
	// Like promotes and marks only this listener's copy. A plain Keep must
	// never overwrite an existing favorite or change another listener's view.
	if choice.Like {
		_, err = tx.ExecContext(ctx, `INSERT INTO track_favorites(user_id,track_id,created_at)
 VALUES ($1,$2,now()) ON CONFLICT (user_id,track_id) DO NOTHING`, user, receipt.TrackID)
		if err != nil {
			return zero, err
		}
		receipt.Liked = true
	}
	if receipt.PlaylistID != 0 {
		var existing int64
		err = tx.QueryRowContext(ctx, `SELECT t.id FROM playlist_tracks pt JOIN tracks t ON t.id=pt.track_id
   WHERE pt.playlist_id=$1 AND t.mb_verified AND t.mb_recording_id=$2 ORDER BY (t.id=$3) DESC,t.id LIMIT 1`, receipt.PlaylistID, mbid, receipt.TrackID).Scan(&existing)
		switch {
		case errors.Is(err, sql.ErrNoRows):
			result, err := appendPlaylistTracksLocked(ctx, tx, receipt.PlaylistID, []int64{receipt.TrackID})
			if err != nil {
				return zero, err
			}
			receipt.Added = len(result.Added) == 1
		case err != nil:
			return zero, err
		case existing != receipt.TrackID:
			return zero, catalog.ErrChanged
		}
	}
	if !owned {
		current, err := playbackGrant(ctx, tx, user, mbid, choice.SourceID)
		if err != nil {
			return zero, err
		}
		if current != checked {
			return zero, catalog.ErrChanged
		}
	}
	if err = tx.Commit(); err != nil {
		return zero, fmt.Errorf("commit catalog save: %w", err)
	}
	return receipt, nil
}

func pinCatalogTrack(ctx context.Context, tx *sql.Tx, user uuid.UUID, checked catalog.Audio) (int64, error) {
	var trackID int64
	err := tx.QueryRowContext(ctx, `SELECT COALESCE(track_id,0) FROM catalog_grants WHERE recording_id=$1 AND source_id=$2 FOR UPDATE`, checked.RecordingID, checked.SourceID).Scan(&trackID)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, catalog.ErrChanged
	}
	if err != nil {
		return 0, err
	}
	if trackID != 0 {
		if err = tx.QueryRowContext(ctx, `SELECT id FROM tracks WHERE id=$1 FOR UPDATE`, trackID).Scan(&trackID); err != nil {
			return 0, err
		}
	}
	current, err := playbackGrant(ctx, tx, user, checked.RecordingID, checked.SourceID)
	if err != nil {
		return 0, err
	}
	if current != checked {
		return 0, catalog.ErrChanged
	}
	if trackID != 0 {
		return trackID, nil
	}
	// Keep precisely the chosen master. Title normalization cannot direct a Keep
	// to a different upload, edition, or private copy with similar labels.
	identity := fmt.Sprintf("%x", sha256.Sum256([]byte("soundq-catalog-v1:"+checked.SourceID)))
	err = tx.QueryRowContext(ctx, `INSERT INTO tracks(identity_hash,title,artist,album,version,duration_ms,mb_recording_id,mb_artist_id,mb_verified,
  storage_key,source_file_hash,file_size_bytes,sample_rate_hz,codec,channels,content_type,source_type)
  SELECT $1,left(e.record->>'title',500),left(e.record->>'artist',500),left(e.record->>'album',500),left(e.record->>'version',100),
   (g.frames::bigint*1000+g.sample_rate/2)/g.sample_rate,e.mbid,e.artist_ids[1],true,g.storage_key,g.source_file_hash,g.file_size_bytes,g.sample_rate,'mp3',2,'audio/mpeg','catalog'
  FROM catalog_grants g CROSS JOIN LATERAL (
    SELECT mbid,record,artist_ids FROM catalog_entries WHERE kind='song' AND mbid=g.recording_id
      AND NOT EXISTS(SELECT 1 FROM radio_media WHERE source_id=g.source_id)
    UNION ALL
    SELECT recording_id,record,ARRAY[(record->'artistMbids'->>0)::uuid] FROM radio_media
      WHERE source_id=g.source_id AND recording_id=g.recording_id
  ) e WHERE g.source_id=$2 RETURNING id`, identity, checked.SourceID).Scan(&trackID)
	if err != nil {
		return 0, err
	}
	_, err = tx.ExecContext(ctx, `UPDATE catalog_grants SET track_id=$1 WHERE source_id=$2`, trackID, checked.SourceID)
	return trackID, err
}
