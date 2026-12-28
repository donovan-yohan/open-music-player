package mbexport

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"time"
)

var ErrContinuity = errors.New("replica journal cannot prove continuity; take a new snapshot")
var ErrNoChanges = errors.New("replica has no newer packet")

// Export writes a snapshot when from is zero. Otherwise from is the sequence
// already published by the consumer. No footer means the stream is unusable.
func Export(ctx context.Context, db *sql.DB, dst io.Writer, from int64) (Stats, error) {
	return ExportSince(ctx, db, dst, from, time.Time{})
}

// ExportSince additionally checks the published timestamp of the anchor packet
// when available. It reads the anchor and all dependents in the same snapshot.
func ExportSince(ctx context.Context, db *sql.DB, dst io.Writer, from int64, asOf time.Time) (Stats, error) {
	if from < 0 {
		return Stats{}, errors.New("negative base sequence")
	}
	tx, err := db.BeginTx(ctx, &sql.TxOptions{Isolation: sql.LevelRepeatableRead, ReadOnly: true})
	if err != nil {
		return Stats{}, fmt.Errorf("start replica read: %w", err)
	}
	defer tx.Rollback()
	if _, err = tx.ExecContext(ctx, `SET LOCAL search_path=pg_catalog`); err != nil {
		return Stats{}, err
	}
	h := header{Format: "soundq-catalog-v1", Kind: "snapshot", From: from}
	var rows, id int
	err = tx.QueryRowContext(ctx, `SELECT count(*) OVER (),id,current_schema_sequence,current_replication_sequence,last_replication_date
  FROM musicbrainz.replication_control LIMIT 1`).Scan(&rows, &id, &h.Schema, &h.Sequence, &h.AsOf)
	if err != nil {
		return Stats{}, fmt.Errorf("read replica watermark: %w", err)
	}
	h.AsOf = h.AsOf.UTC()
	if rows != 1 || id != 1 || h.Schema != 31 || h.Sequence <= 0 || h.AsOf.IsZero() || h.AsOf.Year() < 1 || h.AsOf.Year() > 9999 {
		return Stats{}, errors.New("invalid replica watermark or unsupported schema")
	}
	if from > 0 {
		h.Kind = "delta"
		if err := openDelta(ctx, tx, h, asOf); err != nil {
			return Stats{}, err
		}
	}
	out := bufio.NewWriterSize(dst, 64<<10)
	digest := sha256.New()
	stream := io.MultiWriter(out, digest)
	if err = json.NewEncoder(stream).Encode(h); err != nil {
		return Stats{}, err
	}
	stats := Stats{Sequence: h.Sequence}
	var line bytes.Buffer
	encoder := json.NewEncoder(&line)
	encoder.SetEscapeHTML(false)
	emit := func(r row, limited bool) error {
		line.Reset()
		if err := encoder.Encode(r); err != nil {
			return err
		}
		if line.Len() > 1<<20 {
			return errors.New("catalog line exceeds 1 MiB")
		}
		if _, err := stream.Write(line.Bytes()); err != nil {
			return err
		}
		stats.Count++
		if limited {
			stats.Limited++
		}
		return nil
	}

	for {
		var page map[string][]string
		if from > 0 {
			page, err = nextPage(ctx, tx)
			if err != nil {
				return Stats{}, fmt.Errorf("read changed keys: %w", err)
			}
			if len(page) == 0 {
				break
			}
		}
		for _, p := range projections {
			if from > 0 && len(page[p.kind]) == 0 {
				continue
			}
			if err := p.write(ctx, tx, page[p.kind], emit); err != nil {
				return Stats{}, fmt.Errorf("project %s: %w", p.kind, err)
			}
		}
		if from == 0 {
			break
		}
	}
	if from == 0 && stats.Count == 0 {
		return Stats{}, errors.New("empty snapshot")
	}
	if err = tx.Commit(); err != nil {
		return Stats{}, fmt.Errorf("end replica read: %w", err)
	}
	end := footer{End: true, Count: stats.Count, SHA256: fmt.Sprintf("%x", digest.Sum(nil))}
	if err = json.NewEncoder(out).Encode(end); err != nil {
		return Stats{}, err
	}
	if err = out.Flush(); err != nil {
		return Stats{}, err
	}
	return stats, nil
}
