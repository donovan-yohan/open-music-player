package db

import (
	"context"
	"database/sql"
	"strings"
	"unicode"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/radio"
)

// LibraryStarters needs neither a catalog publication nor a verified recording.
// Use only the listener's own copies and display credits. Release the snapshot
// before the handler checks storage and revalidates the exact memberships.
func (r *CatalogRepository) LibraryStarters(ctx context.Context, user uuid.UUID) ([]radio.Candidate, string, error) {
	ctx, cancel := context.WithTimeout(ctx, radioReadTimeout)
	defer cancel()
	tx, err := r.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true, Isolation: sql.LevelRepeatableRead})
	if err != nil {
		return nil, "", err
	}
	defer tx.Rollback()
	p, err := readTaste(ctx, tx, user)
	if err != nil || len(p.Songs) == 0 {
		return nil, "", err
	}
	excluded, blocked, err := recommendationFilters(ctx, tx, user)
	if err != nil {
		return nil, "", err
	}
	rows, err := tx.QueryContext(ctx, `WITH membership AS MATERIALIZED (
  SELECT track_id, xmin::text AS revision FROM user_library
  WHERE user_id=$1 ORDER BY track_id DESC LIMIT $2
 ) SELECT t.id, COALESCE(o.title,t.title), COALESCE(o.artist,t.artist,''), t.storage_key, m.revision, t.xmin::text
 FROM membership m JOIN tracks t ON t.id=m.track_id
 LEFT JOIN track_metadata_overrides o ON o.track_id=t.id AND o.user_id=$1
 WHERE (t.private_owner_id IS NULL OR t.private_owner_id=$1) AND `+radioEligibility+`
   AND (t.mb_recording_id IS NULL OR t.mb_recording_id <> ALL($3::uuid[]))
   AND (t.mb_artist_id IS NULL OR t.mb_artist_id <> ALL($4::uuid[]))
   AND NOT EXISTS (SELECT 1 FROM catalog_entries e WHERE e.kind='song' AND e.mbid=t.mb_recording_id AND e.artist_ids && $4::uuid[])
 ORDER BY t.id DESC LIMIT $5`, user, radioMembershipWindow, pq.Array(excluded), pq.Array(blocked), radio.CandidateLimit)
	if err != nil {
		return nil, "", err
	}
	defer rows.Close()
	index := p.Index()
	var candidates []radio.Candidate
	for rows.Next() {
		var c radio.Candidate
		if err := rows.Scan(&c.ID, &c.Title, &c.Artist, &c.StorageKey, &c.MembershipRevision, &c.SourceRevision); err != nil {
			return nil, "", err
		}
		c.StorageKey = strings.TrimSpace(c.StorageKey)
		if c.StorageKey == "" || !starterLabel(c.Title) || !starterLabel(c.Artist) {
			continue
		}
		c.Features.Preference = index.Affinity(c.Artist, c.Title)
		candidates = append(candidates, c)
	}
	if err := rows.Err(); err != nil {
		return nil, "", err
	}
	return candidates, p.Revision, tx.Commit()
}

func starterLabel(s string) bool {
	return len(s) <= 2000 && strings.TrimSpace(s) != "" && !strings.ContainsFunc(s, unicode.IsControl) && !strings.Contains(s, "://")
}

func (r *CatalogRepository) CurrentTaste(ctx context.Context, user uuid.UUID, revision string) (bool, error) {
	var current bool
	err := r.db.QueryRowContext(ctx, `SELECT EXISTS (SELECT 1 FROM taste_profiles WHERE user_id=$1 AND revision=$2 AND songs IS NOT NULL)`, user, revision).Scan(&current)
	return current, err
}
