package db

import (
	"context"
	"database/sql"
	"errors"
	"strings"
	"time"
	"unicode"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/storage"
)

// ReserveAudio records an exact operator-approved object before the one-shot Put.
// A retry of an uncertain attempt may inspect the same object but must never
// overwrite it, replay Put, or substitute the same title from another source.
func (r *CatalogRepository) ReserveAudio(ctx context.Context, a catalog.Audio, rights string) (catalog.Audio, bool, error) {
	var zero catalog.Audio
	if !catalog.ValidID(a.SourceID) || !catalog.ValidID(a.RecordingID) || !storage.IsCatalogKey(a.Key) ||
		a.Size <= 0 || a.Size > catalog.MaxSongBytes || (a.Rate != 44100 && a.Rate != 48000) || a.Frames <= 0 || a.Frames > a.Rate*600 ||
		strings.TrimSpace(rights) == "" || len(rights) > 256 || strings.IndexFunc(rights, unicode.IsControl) >= 0 || !time.Now().Before(a.Expires) {
		return zero, false, catalog.ErrInvalid
	}
	a.Expires = a.Expires.UTC().Truncate(time.Microsecond)
	res, err := r.db.ExecContext(ctx, `INSERT INTO catalog_grants(source_id,recording_id,storage_key,source_file_hash,file_size_bytes,sample_rate,frames,can_save,expires_at,rights_ref)
  SELECT $1,mbid,$3,$4,$5,$6,$7,$8,$9,$10 FROM catalog_entries e
  WHERE kind='song' AND mbid=$2 AND duration_ms>0 AND $9::timestamptz>clock_timestamp()
  AND abs(duration_ms::bigint*$6::integer-$7::integer*1000::bigint)<=LEAST(duration_ms/50,2000)*$6::integer::bigint
  FOR SHARE ON CONFLICT (source_id) DO NOTHING`, a.SourceID, a.RecordingID, a.Key, a.SHA256, a.Size, a.Rate, a.Frames, a.CanSave, a.Expires, rights)
	if err != nil {
		return zero, false, err
	}
	n, err := res.RowsAffected()
	if err != nil {
		return zero, false, err
	}
	if n == 1 {
		return a, true, nil
	}
	err = r.db.QueryRowContext(ctx, `SELECT storage_key FROM catalog_grants WHERE source_id=$1 AND recording_id=$2 AND source_file_hash=$3 AND file_size_bytes=$4 AND sample_rate=$5 AND frames=$6 AND can_save=$7 AND expires_at=$8 AND rights_ref=$9 AND revoked_at IS NULL AND expires_at>clock_timestamp()`, a.SourceID, a.RecordingID, a.SHA256, a.Size, a.Rate, a.Frames, a.CanSave, a.Expires, rights).Scan(&a.Key)
	if errors.Is(err, sql.ErrNoRows) {
		return zero, false, catalog.ErrChanged
	}
	return a, false, err
}

// ActivateAudio takes no ownership from a client: only the operator command
// can call it, with an exact readback of the reserved bytes. No track yet.
func (r *CatalogRepository) ActivateAudio(ctx context.Context, a catalog.Audio, objects catalog.AudioStore) error {
	if _, err := a.Read(ctx, objects); err != nil {
		return err
	}
	res, err := r.db.ExecContext(ctx, `UPDATE catalog_grants g SET ready_at=COALESCE(g.ready_at,clock_timestamp()) FROM catalog_entries e
 WHERE source_id=$1 AND recording_id=$2 AND storage_key=$3 AND source_file_hash=$4 AND file_size_bytes=$5 AND sample_rate=$6 AND frames=$7
 AND can_save=$8 AND expires_at=$9 AND revoked_at IS NULL AND expires_at>clock_timestamp()
 AND e.kind='song' AND e.mbid=g.recording_id AND e.duration_ms>0
 AND abs(e.duration_ms::bigint*g.sample_rate-g.frames::bigint*1000)<=LEAST(e.duration_ms/50,2000)*g.sample_rate::bigint`, a.SourceID, a.RecordingID, a.Key, a.SHA256, a.Size, a.Rate, a.Frames, a.CanSave, a.Expires)
	if err != nil {
		return err
	}
	n, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if n != 1 {
		return catalog.ErrChanged
	}
	return nil
}

// PendingAudio is only a recovery check. A missing retained copy must be
// restored under the original receipt, never treated as a failed first Put.
func (r *CatalogRepository) PendingAudio(ctx context.Context, a catalog.Audio) bool {
	var pending bool
	err := r.db.QueryRowContext(ctx, `SELECT ready_at IS NULL AND revoked_at IS NULL AND track_id IS NULL FROM catalog_grants
 WHERE recording_id=$1 AND source_id=$2 AND storage_key=$3 AND source_file_hash=$4`, a.RecordingID, a.SourceID, a.Key, a.SHA256).Scan(&pending)
	return err == nil && pending
}

func (r *CatalogRepository) Revoke(ctx context.Context, recording, source string) error {
	if !catalog.ValidID(recording) || !catalog.ValidID(source) {
		return catalog.ErrInvalid
	}
	res, err := r.db.ExecContext(ctx, `UPDATE catalog_grants SET revoked_at=COALESCE(revoked_at,clock_timestamp()) WHERE source_id=$1 AND recording_id=$2`, source, recording)
	if err != nil {
		return err
	}
	n, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if n == 0 {
		return catalog.ErrNotFound
	}
	return nil
}

func playbackGrant(ctx context.Context, q catalogReader, user uuid.UUID, recording, source string) (catalog.Audio, error) {
	a := catalog.Audio{SourceID: source, RecordingID: recording}
	err := q.QueryRowContext(ctx, `SELECT v.storage_key,v.source_file_hash,v.file_size_bytes,v.sample_rate,v.frames,v.can_save,v.expires_at
  FROM (
  SELECT kind,mbid,duration_ms FROM catalog_entries WHERE kind='song' AND mbid=$2
  AND NOT EXISTS(SELECT 1 FROM radio_media WHERE source_id=$3)
  UNION ALL
  SELECT 'song',m.recording_id,(m.record->>'durationMs')::integer `+offeredRecording+` AND m.source_id=$3
  ) e CROSS JOIN LATERAL (SELECT g.* `+exactGrant+` AND g.source_id=$3) v`, user, recording, source).
		Scan(&a.Key, &a.SHA256, &a.Size, &a.Rate, &a.Frames, &a.CanSave, &a.Expires)
	if errors.Is(err, sql.ErrNoRows) {
		return catalog.Audio{}, catalog.ErrNotFound
	}
	a.Expires = a.Expires.UTC()
	return a, err
}

func (r *CatalogRepository) Audio(ctx context.Context, user uuid.UUID, recording, source string) (catalog.Audio, error) {
	if user == uuid.Nil || !catalog.ValidID(recording) || !catalog.ValidID(source) {
		return catalog.Audio{}, catalog.ErrInvalid
	}
	return playbackGrant(ctx, r.db, user, recording, source)
}
