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
	"hash"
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
	tx, h, err := openReplica(ctx, db, "soundq-catalog-v1")
	if err != nil {
		return Stats{}, err
	}
	defer tx.Rollback()
	h.From = from
	if from > 0 {
		h.Kind = "delta"
		if err := openDelta(ctx, tx, h, asOf); err != nil {
			return Stats{}, err
		}
	}
	out, err := newStream(dst, h, 1<<20)
	if err != nil {
		return Stats{}, err
	}
	stats := Stats{Sequence: h.Sequence}
	emit := func(r row, limited bool) error {
		if err := out.emit(r); err != nil {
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
	if err = out.end(); err != nil {
		return Stats{}, err
	}
	return stats, nil
}

// openReplica starts the one read-only snapshot an export is cut from. The
// caller rolls it back.
func openReplica(ctx context.Context, db *sql.DB, format string) (*sql.Tx, header, error) {
	h := header{Format: format, Kind: "snapshot"}
	tx, err := db.BeginTx(ctx, &sql.TxOptions{Isolation: sql.LevelRepeatableRead, ReadOnly: true})
	if err != nil {
		return nil, h, fmt.Errorf("start replica read: %w", err)
	}
	var rows, id int
	if _, err = tx.ExecContext(ctx, `SET LOCAL search_path=pg_catalog`); err == nil {
		err = tx.QueryRowContext(ctx, `SELECT count(*) OVER (),id,current_schema_sequence,current_replication_sequence,last_replication_date
  FROM musicbrainz.replication_control LIMIT 1`).Scan(&rows, &id, &h.Schema, &h.Sequence, &h.AsOf)
	}
	h.AsOf = h.AsOf.UTC()
	switch {
	case err != nil:
		err = fmt.Errorf("read replica watermark: %w", err)
	case rows != 1 || id != 1 || h.Schema != 31 || h.Sequence <= 0 || h.AsOf.IsZero() || h.AsOf.Year() < 1 || h.AsOf.Year() > 9999:
		err = errors.New("invalid replica watermark or unsupported schema")
	default:
		return tx, h, nil
	}
	tx.Rollback()
	return nil, h, err
}

// stream writes a header, one JSON value per line and a footer that counts
// and hashes everything before it.
type stream struct {
	out     *bufio.Writer
	digest  hash.Hash
	line    bytes.Buffer
	encoder *json.Encoder
	limit   int
	count   int64
}

func newStream(dst io.Writer, h header, limit int) (*stream, error) {
	s := &stream{out: bufio.NewWriterSize(dst, 64<<10), digest: sha256.New(), limit: limit}
	s.encoder = json.NewEncoder(&s.line)
	s.encoder.SetEscapeHTML(false)
	err := s.emit(h)
	s.count = 0
	return s, err
}

func (s *stream) emit(v any) error {
	s.line.Reset()
	if err := s.encoder.Encode(v); err != nil {
		return err
	}
	if s.line.Len() > s.limit {
		return fmt.Errorf("catalog line exceeds %d MiB", s.limit>>20)
	}
	s.count++
	s.digest.Write(s.line.Bytes())
	_, err := s.out.Write(s.line.Bytes())
	return err
}

func (s *stream) end() error {
	if err := json.NewEncoder(s.out).Encode(footer{End: true, Count: s.count, SHA256: fmt.Sprintf("%x", s.digest.Sum(nil))}); err != nil {
		return err
	}
	return s.out.Flush()
}
