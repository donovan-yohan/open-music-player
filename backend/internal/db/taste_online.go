package db

import (
	"context"
	"database/sql"
	"slices"
	"time"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/taste"
)

// A checked revision covers both the reviewed songs and any linked artist IDs.
// Only an absent catalog (not a failed read) permits external matching.
func (r *CatalogRepository) CheckTasteOnline(ctx context.Context, user uuid.UUID, revision string) error {
	return checkTasteOnline(ctx, r.db, user, revision)
}

func checkTasteOnline(ctx context.Context, q catalogReader, user uuid.UUID, revision string) error {
	var ok bool
	err := q.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM taste_profiles WHERE user_id=$1 AND revision=$2 AND songs IS NOT NULL)
	AND NOT EXISTS(SELECT 1 FROM catalog_publication WHERE id=1)`, user, revision).Scan(&ok)
	if err != nil {
		return err
	}
	if !ok {
		return catalog.ErrChanged
	}
	return nil
}

// Provider metadata cannot carry a source, a save permission or a Library ID.
// Re-project from current feedback and membership even for a warm daily read.
func (r *CatalogRepository) OnlinePicks(ctx context.Context, user uuid.UUID, revision string, records []catalog.Identity, now time.Time) (taste.Picks, error) {
	tx, err := r.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true, Isolation: sql.LevelRepeatableRead})
	if err != nil {
		return taste.Picks{}, err
	}
	defer tx.Rollback()
	if err := checkTasteOnline(ctx, tx, user, revision); err != nil {
		return taste.Picks{}, err
	}
	p, err := readTaste(ctx, tx, user)
	if err != nil {
		return taste.Picks{}, err
	}
	if p.Revision != revision || len(p.OnlineArtists) == 0 {
		return taste.Picks{}, catalog.ErrChanged
	}
	excluded, blocked, err := recommendationFilters(ctx, tx, user)
	if err != nil {
		return taste.Picks{}, err
	}
	var ids []string
	for _, rec := range records {
		ids = append(ids, rec.MBID)
	}
	var owned []string
	err = tx.QueryRowContext(ctx, `SELECT ARRAY(SELECT DISTINCT t.mb_recording_id FROM user_library l JOIN tracks t ON t.id=l.track_id
	 WHERE l.user_id=$1 AND t.mb_recording_id=ANY($2::uuid[]))`, user, pq.Array(ids)).Scan(pq.Array(&owned))
	if err != nil {
		return taste.Picks{}, err
	}
	if err = tx.Commit(); err != nil {
		return taste.Picks{}, err
	}
	var seeds []catalog.Seed
	for _, id := range p.OnlineArtists {
		if !slices.Contains(blocked, id) {
			seeds = append(seeds, artistOnlySeed(id, ""))
		}
	}
	var hits []catalog.Hit
	for _, rec := range records {
		if slices.Contains(owned, rec.MBID) || slices.Contains(excluded, rec.MBID) || len(rec.ArtistMBIDs) != 1 || slices.Contains(blocked, rec.ArtistMBIDs[0]) {
			continue
		}
		hits = append(hits, catalog.Hit{Record: catalog.Record{Identity: rec}, Entry: catalog.Entry{Identity: rec}})
	}
	return p.Index().Rank(revision, "musicbrainz", now, seeds, hits), nil
}
