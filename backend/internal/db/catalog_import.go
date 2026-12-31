package db

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"time"

	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/catalog"
)

type CatalogRepository struct{ db *DB }

func NewCatalogRepository(database *DB) *CatalogRepository { return &CatalogRepository{db: database} }

type CatalogPublication struct {
	catalog.Revision
	Digest string `json:"digest"`
}
type ImportReport struct {
	CatalogPublication
	Rows    int64 `json:"rows"`
	Changed int64 `json:"changed"`
	Removed int64 `json:"removed"`
	Replay  bool  `json:"replay"`
}

type catalogReader interface {
	QueryRowContext(context.Context, string, ...any) *sql.Row
	QueryContext(context.Context, string, ...any) (*sql.Rows, error)
}

func readPublication(ctx context.Context, q catalogReader) (CatalogPublication, error) {
	var p CatalogPublication
	err := q.QueryRowContext(ctx, `SELECT sequence,as_of,digest FROM catalog_publication WHERE id=1`).Scan(&p.Sequence, &p.AsOf, &p.Digest)
	if errors.Is(err, sql.ErrNoRows) {
		return p, catalog.ErrUnpublished
	}
	p.AsOf = p.AsOf.UTC()
	return p, err
}

func (r *CatalogRepository) Publication(ctx context.Context) (CatalogPublication, error) {
	return readPublication(ctx, r.db)
}

// Import stages the whole verified batch under a single writer lock. Readers
// continue seeing the prior publication until metadata and watermark commit.
// Replacing an existing snapshot needs an explicit expected current sequence.
func (r *CatalogRepository) Import(ctx context.Context, input io.Reader, replaceAt int64) (ImportReport, error) {
	var result ImportReport
	feed, err := catalog.NewFeed(input)
	if err != nil {
		return result, err
	}
	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return result, err
	}
	defer tx.Rollback()
	if _, err = tx.ExecContext(ctx, `SELECT pg_advisory_xact_lock(hashtextextended('soundq_catalog_publication',0))`); err != nil {
		return result, err
	}
	current, err := readPublication(ctx, tx)
	if err != nil && !errors.Is(err, catalog.ErrUnavailable) {
		return result, err
	}
	feed.AsOf = feed.AsOf.UTC().Truncate(time.Microsecond)
	if feed.Sequence < current.Sequence || feed.AsOf.Before(current.AsOf) {
		return result, errors.New("refusing an older catalog revision")
	}
	result.Replay = feed.Sequence == current.Sequence
	if !result.Replay && ((feed.Kind == "delta" && (current.Sequence != feed.From || replaceAt != 0)) || (feed.Kind == "snapshot" && replaceAt != current.Sequence)) {
		return result, fmt.Errorf("catalog base mismatch at sequence %d; require contiguous delta or explicit snapshot replacement", current.Sequence)
	}
	stage := func(catalog.Record) error { return nil }
	var stmt *sql.Stmt
	if !result.Replay {
		_, err = tx.ExecContext(ctx, `CREATE TEMP TABLE catalog_stage (
    kind TEXT NOT NULL,mbid UUID NOT NULL,record JSONB,title_key TEXT,terms TEXT[],
    artist_ids UUID[], album_ids UUID[],released_on DATE,weight INTEGER,duration_ms INTEGER
   ) ON COMMIT DROP`)
		if err != nil {
			return result, err
		}
		stmt, err = tx.PrepareContext(ctx, pq.CopyIn("catalog_stage", "kind", "mbid", "record", "title_key", "terms", "artist_ids", "album_ids", "released_on", "weight", "duration_ms"))
		if err != nil {
			return result, err
		}
		defer stmt.Close()
		stage = func(row catalog.Record) error {
			if row.Deleted {
				_, err := stmt.ExecContext(ctx, row.Kind, row.MBID, nil, nil, nil, nil, nil, nil, nil, nil)
				return err
			}
			data, err := json.Marshal(row)
			if err != nil {
				return err
			}
			key, terms := row.Keys()
			var date any
			// A year/month alone cannot establish a release day.
			if len(row.ReleaseDate) == 10 {
				date = row.ReleaseDate
			}
			artists := row.ArtistMBIDs
			if artists == nil {
				artists = []string{}
			}
			_, err = stmt.ExecContext(ctx, row.Kind, row.MBID, string(data), key, pq.Array(terms), pq.Array(artists), pq.Array(row.Groups()), date, row.Weight, row.DurationMS)
			return err
		}
	}
	if err = feed.Read(stage); err != nil {
		return result, err
	}
	result.CatalogPublication = CatalogPublication{Revision: feed.Revision, Digest: feed.Digest}
	result.Rows = feed.Count
	if result.Replay {
		if current.Digest != feed.Digest {
			return ImportReport{}, errors.New("same catalog sequence with different content")
		}
		return result, nil
	}
	if _, err = stmt.ExecContext(ctx); err != nil {
		return result, fmt.Errorf("finish catalog staging: %w", err)
	}
	if err = stmt.Close(); err != nil {
		return result, err
	}
	if _, err = tx.ExecContext(ctx, `ALTER TABLE catalog_stage ADD PRIMARY KEY(kind,mbid); ANALYZE catalog_stage`); err != nil {
		return result, fmt.Errorf("catalog requires one final row per identity: %w", err)
	}
	remove := `DELETE FROM catalog_entries e USING catalog_stage s WHERE s.record IS NULL AND (s.kind,s.mbid)=(e.kind,e.mbid)`
	if feed.Kind == "snapshot" && current.Sequence != 0 {
		remove = `DELETE FROM catalog_entries e WHERE NOT EXISTS(SELECT 1 FROM catalog_stage s WHERE (s.kind,s.mbid)=(e.kind,e.mbid))`
	}
	deleted, err := tx.ExecContext(ctx, remove)
	if err != nil {
		return result, fmt.Errorf("withdraw catalog entries: %w", err)
	}
	if result.Removed, err = deleted.RowsAffected(); err != nil {
		return result, err
	}
	// A reservation may commit while DELETE waits for its recording lock. A
	// separate READ COMMITTED statement sees it before metadata can return.
	if result.Removed > 0 {
		if _, err = tx.ExecContext(ctx, `UPDATE catalog_grants g SET revoked_at=clock_timestamp()
 WHERE g.revoked_at IS NULL AND NOT EXISTS(SELECT 1 FROM radio_media h WHERE h.source_id=g.source_id)
 AND NOT EXISTS(SELECT 1 FROM catalog_entries e WHERE e.kind='song' AND e.mbid=g.recording_id)`); err != nil {
			return result, fmt.Errorf("withdraw catalog grants: %w", err)
		}
	}
	// Filter unchanged entries before ON CONFLICT: even a skipped UPDATE
	// would otherwise lock every track on a replacement snapshot.
	changed, err := tx.ExecContext(ctx, `INSERT INTO catalog_entries AS e(kind,mbid,record,title_key,terms,artist_ids,album_ids,released_on,weight,duration_ms)
  SELECT s.kind,s.mbid,s.record,s.title_key,array_to_tsvector(s.terms),s.artist_ids,s.album_ids,s.released_on,s.weight,s.duration_ms
  FROM catalog_stage s LEFT JOIN catalog_entries old ON old.kind=s.kind AND old.mbid=s.mbid
  WHERE s.record IS NOT NULL AND old.record IS DISTINCT FROM s.record
  ON CONFLICT(kind,mbid) DO UPDATE SET record=EXCLUDED.record,title_key=EXCLUDED.title_key,terms=EXCLUDED.terms,
  artist_ids=EXCLUDED.artist_ids,album_ids=EXCLUDED.album_ids,released_on=EXCLUDED.released_on,weight=EXCLUDED.weight,duration_ms=EXCLUDED.duration_ms`)
	if err != nil {
		return result, fmt.Errorf("publish catalog entries: %w", err)
	}
	result.Changed, err = changed.RowsAffected()
	if err != nil {
		return result, err
	}
	if _, err = tx.ExecContext(ctx, `INSERT INTO catalog_publication(id,sequence,as_of,digest) VALUES(1,$1,$2,$3)
   ON CONFLICT(id) DO UPDATE SET sequence=EXCLUDED.sequence,as_of=EXCLUDED.as_of,digest=EXCLUDED.digest,published_at=NOW()`, feed.Sequence, feed.AsOf, feed.Digest); err != nil {
		return result, err
	}
	if err = tx.Commit(); err != nil {
		return ImportReport{}, fmt.Errorf("commit catalog publication: %w", err)
	}
	return result, nil
}
