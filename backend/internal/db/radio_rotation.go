package db

import (
	"context"
	"database/sql"

	"github.com/lib/pq"
)

func lockRadioAdmission(ctx context.Context, tx *sql.Tx) error {
	_, err := tx.ExecContext(ctx, `SELECT pg_advisory_xact_lock(hashtextextended('soundq:radio:admit',0))`)
	return err
}

// A source ID belongs to one approval lifetime. Remove that ID and its offers
// together, leaving a kept track playable only through its Library membership.
// Pending searches have not chosen a provider yet, so withdrawing a network
// approval retires those offers too. No object I/O runs inside this transaction.
func retireRadioOrigins(ctx context.Context, tx *sql.Tx, disconnect string) error {
	if err := lockRadioAdmission(ctx, tx); err != nil {
		return err
	}
	var origins pq.StringArray
	var network, known bool
	err := tx.QueryRowContext(ctx, `SELECT array_agg(id),COALESCE(bool_or(provider<>'local'),false),
    $1='' OR EXISTS(SELECT 1 FROM radio_origins WHERE id=NULLIF($1,'')::uuid)
  FROM radio_origins WHERE enabled AND (expires_at<=clock_timestamp() OR id=NULLIF($1,'')::uuid)`, disconnect).Scan(&origins, &network, &known)
	if err != nil {
		return err
	}
	if !known {
		return sql.ErrNoRows
	}
	if len(origins) == 0 {
		return nil
	}
	// Keep locks the media row before the grant. Wait for it in the same order
	// and read track_id in a fresh statement after the winning Keep commits.
	if _, err = tx.ExecContext(ctx, `SELECT pg_advisory_xact_lock(hashtextextended('soundq:radio:publish',0))`); err != nil {
		return err
	}
	var sources pq.StringArray
	err = tx.QueryRowContext(ctx, `WITH detached AS (
  DELETE FROM radio_media m WHERE m.origin_id=ANY($1::uuid[]) OR
    ($2 AND m.origin_id IS NULL AND EXISTS (SELECT 1 FROM radio_offers o WHERE o.source_id=m.source_id))
  RETURNING source_id)
 SELECT array_agg(source_id) FROM detached`, origins, network).Scan(&sources)
	if err != nil {
		return err
	}
	// Detached grants must not become ordinary catalog grants, even if the same
	// recording appears later in a publication. Keep the retained asset receipt.
	if _, err = tx.ExecContext(ctx, `UPDATE catalog_grants SET revoked_at=COALESCE(revoked_at,clock_timestamp())
   WHERE source_id=ANY($1::uuid[]) AND track_id IS NOT NULL`, sources); err != nil {
		return err
	}
	if _, err = tx.ExecContext(ctx, `WITH unsaved AS (
   DELETE FROM catalog_grants WHERE source_id=ANY($1::uuid[]) AND track_id IS NULL RETURNING storage_key)
  INSERT INTO radio_retirements(storage_key,after_at) SELECT storage_key,now() FROM unsaved WHERE storage_key LIKE 'catalog-audio/%'`, sources); err != nil {
		return err
	}
	_, err = tx.ExecContext(ctx, `UPDATE radio_origins SET enabled=false WHERE id=ANY($1::uuid[])`, origins)
	return err
}

func (d *DB) retireRadio(ctx context.Context, id string) error {
	tx, err := d.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err = retireRadioOrigins(ctx, tx, id); err != nil {
		return err
	}
	return tx.Commit()
}
