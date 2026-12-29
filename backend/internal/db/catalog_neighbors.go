package db

import (
	"context"
	"database/sql"
	"time"

	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/catalog"
)

// StoreNeighbors stores only a public reference and ranked recording IDs. The
// name, artist, edition, availability and permission all come from SoundQ.
func (r *CatalogRepository) StoreNeighbors(ctx context.Context, n catalog.RecordingNeighbors) error {
	if !n.Valid() {
		return catalog.ErrInvalid
	}
	stamp := n.RetrievedAt.UTC().Truncate(time.Microsecond)
	res, err := r.db.ExecContext(ctx, `INSERT INTO catalog_neighbors(recording_id,algorithm,related,retrieved_at)
 SELECT $1,$2,$3::uuid[],$4::timestamptz
 WHERE $4::timestamptz BETWEEN now()-interval '30 days' AND clock_timestamp()
 ON CONFLICT (recording_id) DO UPDATE SET algorithm=excluded.algorithm,related=excluded.related,retrieved_at=excluded.retrieved_at
 WHERE catalog_neighbors.retrieved_at < excluded.retrieved_at OR
 (catalog_neighbors.retrieved_at = excluded.retrieved_at AND catalog_neighbors.related=excluded.related AND catalog_neighbors.algorithm=excluded.algorithm)`, n.MBID, catalog.RecordingAlgorithm, pq.Array(n.Related), stamp)
	if err != nil {
		return err
	}
	if count, err := res.RowsAffected(); err != nil || count != 1 {
		return catalog.ErrChanged
	}
	return nil
}

func expandRecordingNeighbors(ctx context.Context, tx *sql.Tx, seeds []catalog.Seed) error {
	ids := make([]string, 0, len(seeds))
	for _, seed := range seeds {
		if seed.MBID != "" {
			ids = append(ids, seed.MBID)
		}
	}
	rows, err := tx.QueryContext(ctx, `SELECT recording_id,related FROM catalog_neighbors
 WHERE recording_id=ANY($1::uuid[]) AND algorithm=$2 AND retrieved_at BETWEEN now()-interval '30 days' AND now()`, pq.Array(ids), catalog.RecordingAlgorithm)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var id string
		var related []string
		if err := rows.Scan(&id, pq.Array(&related)); err != nil {
			return err
		}
		for i := range seeds {
			if seeds[i].MBID == id {
				seeds[i].RelatedMBIDs = append(seeds[i].RelatedMBIDs, related...)
			}
		}
	}
	return rows.Err()
}
