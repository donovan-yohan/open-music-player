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
	return checkUnpublishedTaste(ctx, r.db, user, revision)
}

func checkUnpublishedTaste(ctx context.Context, q catalogReader, user uuid.UUID, revision string) error {
	var ok bool
	err := q.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM taste_profiles WHERE user_id=$1 AND revision=$2 AND (songs IS NOT NULL OR spotify_songs IS NOT NULL))
	AND NOT EXISTS(SELECT 1 FROM catalog_publication WHERE id=1)`, user, revision).Scan(&ok)
	if err != nil {
		return err
	}
	if !ok {
		return catalog.ErrChanged
	}
	return nil
}

func (r *CatalogRepository) OnlinePicks(ctx context.Context, user uuid.UUID, revision string, records []catalog.Identity, now time.Time) (taste.Picks, error) {
	metadata := make([]catalog.Record, len(records))
	for i, rec := range records {
		metadata[i].Identity = rec
	}
	p, hits, err := r.EligibleTasteMetadata(ctx, user, revision, metadata)
	if err != nil {
		return taste.Picks{}, err
	}
	if len(p.OnlineArtists) == 0 || len(p.Imports.YouTube)+len(p.Imports.Spotify) == 0 {
		return taste.Picks{}, catalog.ErrChanged
	}
	var seeds []catalog.Seed
	for _, id := range p.OnlineArtists {
		seeds = append(seeds, artistOnlySeed(id, ""))
	}
	return p.Index().Rank(revision, "musicbrainz", now, seeds, hits), nil
}

// EligibleTasteMetadata rechecks publication, membership and feedback after a
// lookup. Neither the local snapshot nor a provider grants audio or save rights.
func (r *CatalogRepository) EligibleTasteMetadata(ctx context.Context, user uuid.UUID, revision string, records []catalog.Record) (taste.Profile, []catalog.Hit, error) {
	tx, err := r.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true, Isolation: sql.LevelRepeatableRead})
	if err != nil {
		return taste.Profile{}, nil, err
	}
	defer tx.Rollback()
	// Local index picks need no import. Provider admission still requires
	// checkUnpublishedTaste before dispatch and linked IDs in OnlinePicks.
	var published bool
	if err := tx.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM catalog_publication WHERE id=1)`).Scan(&published); err != nil {
		return taste.Profile{}, nil, err
	}
	if published {
		return taste.Profile{}, nil, catalog.ErrChanged
	}
	p, err := readListeningTaste(ctx, tx, user)
	if err != nil {
		return taste.Profile{}, nil, err
	}
	if p.Revision != revision {
		return taste.Profile{}, nil, catalog.ErrChanged
	}
	excluded, blocked, err := recommendationFilters(ctx, tx, user)
	if err != nil {
		return taste.Profile{}, nil, err
	}
	var ids []string
	for _, rec := range records {
		ids = append(ids, rec.MBID)
	}
	var owned []string
	err = tx.QueryRowContext(ctx, `SELECT ARRAY(SELECT DISTINCT t.mb_recording_id FROM user_library l JOIN tracks t ON t.id=l.track_id
	 WHERE l.user_id=$1 AND t.mb_recording_id=ANY($2::uuid[]))`, user, pq.Array(ids)).Scan(pq.Array(&owned))
	if err != nil {
		return taste.Profile{}, nil, err
	}
	if err = tx.Commit(); err != nil {
		return taste.Profile{}, nil, err
	}
	var hits []catalog.Hit
	for _, rec := range records {
		if slices.Contains(owned, rec.MBID) || slices.Contains(excluded, rec.MBID) || len(rec.ArtistMBIDs) != 1 || slices.Contains(blocked, rec.ArtistMBIDs[0]) {
			continue
		}
		hits = append(hits, catalog.Hit{Record: rec, Entry: catalog.Entry{Identity: rec.Identity}})
	}
	return p, hits, nil
}
