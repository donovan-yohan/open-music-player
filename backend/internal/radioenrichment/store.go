package radioenrichment

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/reccobeats"
)

// One reservation covers both providers and expires well after the job deadline.
// A crash leaves the conservative outage delay, never an immediate replay.
type job struct {
	token     uuid.UUID
	recording reccobeats.Recording
	isrcs     pq.StringArray
}

// Only canonical catalog identifiers leave the server. Neither a user override
// nor source-native metadata can qualify a recording or supply a query term.
const eligible = `t.private_owner_id IS NULL AND t.mb_verified AND NOT t.metadata_user_edited
    AND t.mb_recording_id <> '00000000-0000-0000-0000-000000000000'
    AND t.duration_ms BETWEEN 1000 AND 86400000 AND t.storage_key ~ '[^[:space:]]'
    AND octet_length(t.title) BETWEEN 1 AND 512 AND t.title ~ '[^[:space:]]' AND t.title !~ '[[:cntrl:]]'
    AND octet_length(t.artist) BETWEEN 1 AND 512 AND t.artist ~ '[^[:space:]]' AND t.artist !~ '[[:cntrl:]]'
    AND EXISTS (SELECT 1 FROM user_library ul WHERE ul.track_id = t.id)`

func (w *Worker) claim(ctx context.Context) (*job, error) {
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	tx, err := w.database.BeginTx(ctx, nil)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	j := &job{token: uuid.New()}
	var acquired bool
	err = tx.QueryRowContext(ctx, `INSERT INTO radio_enrichment_gate(singleton, token, next_at)
        VALUES (true, $1, now() + interval '15 minutes')
        ON CONFLICT (singleton) DO UPDATE SET token=excluded.token, next_at=excluded.next_at
        WHERE radio_enrichment_gate.next_at <= now() RETURNING singleton`, j.token).Scan(&acquired)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}

	r := &j.recording
	err = tx.QueryRowContext(ctx, `SELECT t.mb_recording_id::text, t.title, t.artist, t.duration_ms, c.isrcs
        FROM tracks t LEFT JOIN radio_enrichment_cache c ON c.mbid=t.mb_recording_id
        WHERE `+eligible+` AND t.mb_recording_id <> ALL($1::uuid[])
          AND (c.next_attempt IS NULL OR c.next_attempt <= now())
        ORDER BY c.next_attempt NULLS FIRST, t.id LIMIT 1`, pq.Array(w.pinned.RecordingIDs())).Scan(
		&r.MBID, &r.Title, &r.Artist, &r.DurationMS, &j.isrcs)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	// Reserve this MBID too, so a failed or interrupted row cannot starve the backlog.
	if _, err = tx.ExecContext(ctx, `INSERT INTO radio_enrichment_cache(mbid,next_attempt)
        VALUES ($1, now()+interval '6 hours') ON CONFLICT (mbid) DO UPDATE SET next_attempt=excluded.next_attempt`, r.MBID); err != nil {
		return nil, err
	}
	if err := tx.Commit(); err != nil {
		return nil, err
	}
	return j, nil
}

// Resolve and publish are separate transactions. Only the current claim may
// advance the gate, and no network request runs under a database lock.
func (w *Worker) finish(ctx context.Context, j *job, entry []byte, failed bool, delay time.Duration) error {
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	tx, err := w.database.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var current bool
	if err = tx.QueryRowContext(ctx, `UPDATE radio_enrichment_gate
        SET next_at=now()+$2*interval '1 second', revision=revision+CASE WHEN $3 THEN 1 ELSE 0 END
        WHERE token=$1 RETURNING singleton`, j.token, int64(delay/time.Second), len(entry) > 0).Scan(&current); err != nil {
		return err
	}
	r := j.recording
	var payload any
	if len(entry) > 0 {
		payload = string(entry)
	}
	_, err = tx.ExecContext(ctx, `UPDATE radio_enrichment_cache SET
        isrcs=$2, next_attempt=CASE WHEN $3 THEN next_attempt WHEN cardinality($2::text[])=0 THEN 'infinity'::timestamptz
                                   ELSE now()+interval '30 days' END,
        entry=COALESCE($4::text, entry), published_at=CASE WHEN $4 IS NULL THEN published_at ELSE now() END
        WHERE mbid=$1 AND EXISTS (SELECT 1 FROM tracks t WHERE `+eligible+`
          AND t.mb_recording_id=$1 AND t.title=$5 AND t.artist=$6 AND t.duration_ms=$7)`,
		r.MBID, j.isrcs, failed, payload, r.Title, r.Artist, r.DurationMS)
	if err != nil {
		return err
	}
	return tx.Commit()
}

// A bad read leaves the entire previous generation serving. Closed connections
// and invalid profiles cannot turn an incomplete scan into a catalog replacement.
func (w *Worker) reload(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	var revision int64
	err := w.database.QueryRowContext(ctx, `SELECT revision FROM radio_enrichment_gate WHERE singleton`).Scan(&revision)
	if errors.Is(err, sql.ErrNoRows) || (err == nil && revision == w.revision) {
		return nil
	}
	if err != nil {
		return err
	}
	rows, err := w.database.QueryContext(ctx, `SELECT mbid::text, entry FROM radio_enrichment_cache
        WHERE entry IS NOT NULL ORDER BY published_at DESC, mbid LIMIT 10000`)
	if err != nil {
		return err
	}
	defer rows.Close()
	// Reduce observations one row at a time, rather than accumulating up
	// to 64 full releases per recording during a cold rebuild.
	var scanErr error
	c, err := reccobeats.NewCatalog(func(yield func(reccobeats.Entry) bool) {
		for rows.Next() {
			var id string
			var raw []byte
			var e reccobeats.Entry
			if scanErr = rows.Scan(&id, &raw); scanErr != nil {
				return
			}
			if json.Unmarshal(raw, &e) != nil || id != e.MBID {
				scanErr = errors.New("invalid radio cache row")
				return
			}
			if !yield(e) {
				return
			}
		}
	})
	if err := errors.Join(err, scanErr, rows.Err()); err != nil {
		return err
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	w.live.Store(c)
	w.revision = revision
	return nil
}
