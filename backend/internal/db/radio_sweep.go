package db

import (
	"context"
	"database/sql"
	"errors"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/storage"
)

// Retire the authority to use the object *before* its bytes. A Keep either
// locks this grant first and binds the shared track, or finds no grant. A
// delayed/failed delete can never apply to a replacement (keys are one-use).
func (p *RadioPool) Sweep(ctx context.Context) error {
	if err := p.db.retireRadio(ctx, ""); err != nil {
		return err
	}
	if _, err := p.db.ExecContext(ctx, `DELETE FROM radio_offers WHERE expires_at<=now()`); err != nil {
		return err
	}
	for range 64 {
		err := p.retireOne(ctx)
		if errors.Is(err, sql.ErrNoRows) {
			break
		}
		if err != nil {
			return err
		}
	}
	// A writer that never entered the PUT phase needs no storage cleanup.
	if _, err := p.db.ExecContext(ctx, `DELETE FROM song_downloads WHERE file_size_bytes IS NULL AND hold_until<=now()`); err != nil {
		return err
	}
	for range 64 {
		if err := p.retireDownload(ctx); errors.Is(err, sql.ErrNoRows) {
			break
		} else if err != nil {
			return err
		}
	}
	for range 64 {
		var key string
		err := p.db.QueryRowContext(ctx, `UPDATE radio_retirements SET after_at=now()+interval '10 minutes'
   WHERE storage_key=(SELECT r.storage_key FROM radio_retirements r WHERE r.after_at<=now()
      AND NOT EXISTS(SELECT 1 FROM catalog_grants g WHERE g.storage_key=r.storage_key)
      AND NOT EXISTS(SELECT 1 FROM tracks t WHERE t.storage_key=r.storage_key)
      ORDER BY after_at LIMIT 1 FOR UPDATE SKIP LOCKED) RETURNING storage_key`).Scan(&key)
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		if !storage.IsCatalogKey(key) {
			return catalog.ErrInvalid
		}
		if err = p.store.DeleteObject(ctx, key); err != nil {
			return err
		}
		if _, err = p.db.ExecContext(ctx, `DELETE FROM radio_retirements WHERE storage_key=$1`, key); err != nil {
			return err
		}
	}
	return nil
}

func (p *RadioPool) retireOne(ctx context.Context) error {
	tx, err := p.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var id string
	err = tx.QueryRowContext(ctx, `SELECT m.source_id FROM radio_media m
  WHERE (m.lease_until IS NULL OR m.lease_until<=now())
  AND NOT EXISTS(SELECT 1 FROM radio_offers o WHERE o.source_id=m.source_id AND o.expires_at>now())
  AND NOT EXISTS(SELECT 1 FROM catalog_grants g WHERE g.source_id=m.source_id AND g.track_id IS NOT NULL)
  AND (m.origin_id IS NULL OR m.touched_at<now()-interval '7 days' OR
    `+radioCacheBytes+`>9990000000)
  ORDER BY m.touched_at,m.source_id LIMIT 1 FOR UPDATE OF m SKIP LOCKED`).Scan(&id)
	if err != nil {
		return err
	}
	// Recheck after any concurrent admission, then lock the grant before
	// authorizing the delete. Never clean an object that was promoted.
	var key string
	var pinned bool
	err = tx.QueryRowContext(ctx, `SELECT storage_key,track_id IS NOT NULL FROM catalog_grants WHERE source_id=$1 FOR UPDATE`, id).Scan(&key, &pinned)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return err
	}
	if pinned {
		return sql.ErrNoRows
	}
	if err = tx.QueryRowContext(ctx, `DELETE FROM radio_media m WHERE source_id=$1 AND NOT EXISTS
   (SELECT 1 FROM radio_offers o WHERE o.source_id=m.source_id AND o.expires_at>now()) RETURNING source_id`, id).Scan(&id); err != nil {
		return err
	}
	if key != "" {
		if _, err = tx.ExecContext(ctx, `DELETE FROM catalog_grants WHERE source_id=$1 AND track_id IS NULL`, id); err != nil {
			return err
		}
		if storage.IsDownloadSourceKey(key) {
			return tx.Commit() // Shared download collection checks all references.
		}
		if _, err = tx.ExecContext(ctx, `INSERT INTO radio_retirements(storage_key,after_at) VALUES ($1,now())`, key); err != nil {
			return err
		}
	}
	return tx.Commit()
}
