package mbexport

import (
	"context"
	"database/sql"
	_ "embed"
	"errors"
	"fmt"
	"time"

	"github.com/lib/pq"
)

//go:embed affected.sql
var affected string

func openDelta(ctx context.Context, tx *sql.Tx, h header, asOf time.Time) error {
	if h.From > h.Sequence {
		return ErrContinuity
	}
	// Include the anchor itself. A fresh installation cannot vouch for earlier
	// packets, and a packet whose keys have gone missing isn't an empty packet.
	var anchor *time.Time
	if !asOf.IsZero() {
		anchor = &asOf
	}
	var valid bool
	err := tx.QueryRowContext(ctx, `
 SELECT (SELECT ok FROM soundq_mb.coverage)
    AND count(*)=$2::bigint-$1::bigint+1
    AND bool_and(p.key_count IS NOT DISTINCT FROM
       (SELECT count(*) FROM soundq_mb.touched t WHERE t.xid=p.xid))
    AND bool_or(p.seq=$2 AND p.as_of=$3)
    AND ($4::timestamptz IS NULL OR bool_or(p.seq=$1 AND p.as_of=$4))
    AND (SELECT max(seq) FROM soundq_mb.packet)=$2
 FROM soundq_mb.packet p WHERE p.seq BETWEEN $1 AND $2`, h.From, h.Sequence, h.AsOf, anchor).Scan(&valid)
	if err != nil {
		var pg *pq.Error
		if errors.As(err, &pg) && (pg.Code == "42P01" || pg.Code == "3F000") {
			return fmt.Errorf("%w: %w", ErrContinuity, err)
		}
		return fmt.Errorf("read catalog journal: %w", err)
	}
	if !valid {
		return ErrContinuity
	}
	if h.From == h.Sequence {
		return ErrNoChanges
	}
	_, err = tx.ExecContext(ctx, "DECLARE affected NO SCROLL CURSOR FOR "+affected, h.From, h.Sequence)
	return err
}

// Stream the deduplicated keys in pages, closing each fetch before querying
// the same connection for the current projection. No client-side global set.
func nextPage(ctx context.Context, tx *sql.Tx) (map[string][]string, error) {
	rows, err := tx.QueryContext(ctx, `FETCH FORWARD 512 FROM affected`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	keys := make(map[string][]string)
	for rows.Next() {
		var kind, id string
		if err := rows.Scan(&kind, &id); err != nil {
			return nil, err
		}
		if !validID(id) || (kind != "artist" && kind != "album" && kind != "song") {
			return nil, ErrContinuity
		}
		keys[kind] = append(keys[kind], id)
	}
	return keys, rows.Err()
}
