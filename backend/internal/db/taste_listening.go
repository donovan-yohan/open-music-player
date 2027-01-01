package db

import (
	"context"
	"database/sql"
	"fmt"
	"strings"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/taste"
)

// ListeningTaste is for local ranking only. Revision still belongs to the
// reviewed imports. Never send this projection to a matcher or write it back.
func (r *CatalogRepository) ListeningTaste(ctx context.Context, user uuid.UUID) (taste.Profile, error) {
	tx, err := r.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true, Isolation: sql.LevelRepeatableRead})
	if err != nil {
		return taste.Profile{}, fmt.Errorf("begin listening snapshot: %w", err)
	}
	defer tx.Rollback()
	return readListeningTaste(ctx, tx, user)
}

func readListeningTaste(ctx context.Context, q *sql.Tx, user uuid.UUID) (taste.Profile, error) {
	p, err := readTaste(ctx, q, user)
	if err != nil {
		return taste.Profile{}, err
	}
	excluded, blocked, err := recommendationFilters(ctx, q, user)
	if err != nil {
		return taste.Profile{}, fmt.Errorf("load listening filters: %w", err)
	}
	// Independent account windows bound the work even after a Library clear.
	// Membership and private ownership are checked today, not at event time.
	rows, err := q.QueryContext(ctx, `WITH recent AS MATERIALIZED (
 SELECT track_id,skipped FROM play_events WHERE user_id=$1 AND played_at<=now()
 ORDER BY played_at DESC,id DESC LIMIT 512
 ), favorites AS MATERIALIZED (
 SELECT track_id FROM track_favorites WHERE user_id=$1 AND created_at<=now()
 ORDER BY created_at DESC,track_id DESC LIMIT 256
 ), saved AS MATERIALIZED (
 SELECT track_id FROM user_library WHERE user_id=$1 AND added_at<=now()
 ORDER BY added_at DESC,track_id DESC LIMIT 512
 ), plays AS (
 SELECT track_id,count(*) FILTER(WHERE NOT skipped) AS n,count(*) FILTER(WHERE skipped) AS skips
 FROM recent GROUP BY track_id
 ) SELECT COALESCE(o.artist,t.artist,''),COALESCE(o.title,t.title,''),
 COALESCE(p.n,0),COALESCE(p.skips,0),f.track_id IS NOT NULL
 FROM plays p FULL JOIN favorites f USING(track_id) FULL JOIN saved s USING(track_id)
 JOIN user_library l ON l.user_id=$1 AND l.track_id=COALESCE(p.track_id,f.track_id,s.track_id)
 JOIN tracks t ON t.id=l.track_id
 LEFT JOIN track_metadata_overrides o ON o.user_id=$1 AND o.track_id=t.id
 WHERE (t.private_owner_id IS NULL OR t.private_owner_id=$1) AND `+radioEligibility+`
 AND (p.n>0 OR f.track_id IS NOT NULL OR p.track_id IS NULL)
 AND (t.mb_recording_id IS NULL OR t.mb_recording_id <> ALL($2::uuid[]))
 AND (t.mb_artist_id IS NULL OR t.mb_artist_id <> ALL($3::uuid[]))
 AND NOT EXISTS (SELECT 1 FROM catalog_entries e WHERE e.kind='song' AND e.mbid=t.mb_recording_id AND e.artist_ids && $3::uuid[])`,
		user, pq.Array(excluded), pq.Array(blocked))
	if err != nil {
		return taste.Profile{}, fmt.Errorf("query listening signals: %w", err)
	}
	defer rows.Close()
	var local, saved []taste.Song
	for rows.Next() {
		var s taste.Song
		var plays, skips int
		var favorite bool
		if err := rows.Scan(&s.Artist, &s.Title, &plays, &skips, &favorite); err != nil {
			return taste.Profile{}, fmt.Errorf("scan listening signals: %w", err)
		}
		s.Artist, s.Title = strings.TrimSpace(s.Artist), strings.TrimSpace(s.Title)
		// A save is weaker than one play. A skipped-only track in the
		// event window does not become a seed just because it is saved.
		if plays == 0 && !favorite {
			s.Weight = 12
			if s.Valid() {
				saved = append(saved, s)
			}
			continue
		}
		// A favorite alone beats a casual play. Only repeated skips dampen
		// positive evidence; they never create a seed or erase reviewed taste.
		if plays > 0 {
			s.Weight = 12 + 10*min(plays, 8)
		}
		if favorite {
			s.Weight = min(100, s.Weight+65)
		}
		s.Weight -= min(s.Weight/3, 4*(skips/2))
		if s.Valid() {
			local = append(local, s)
		}
	}
	if err := rows.Err(); err != nil {
		return taste.Profile{}, fmt.Errorf("read listening signals: %w", err)
	}
	return p.WithListening(local, saved), nil
}
