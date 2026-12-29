package db

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"slices"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/taste"
)

func readTaste(ctx context.Context, q catalogReader, user uuid.UUID) (taste.Profile, error) {
	var p taste.Profile
	var data []byte
	err := q.QueryRowContext(ctx, `SELECT revision,songs,online_artists FROM taste_profiles WHERE user_id=$1`, user).Scan(&p.Revision, &data, pq.Array(&p.OnlineArtists))
	if errors.Is(err, sql.ErrNoRows) {
		return taste.Profile{Revision: taste.NoRevision}, nil
	}
	if err != nil {
		return taste.Profile{}, fmt.Errorf("read taste profile: %w", err)
	}
	if data != nil {
		if err := json.Unmarshal(data, &p.Songs); err != nil {
			return taste.Profile{}, fmt.Errorf("decode taste profile: %w", err)
		}
	}
	return p, nil
}

func (r *CatalogRepository) Taste(ctx context.Context, user uuid.UUID) (taste.Profile, error) {
	return readTaste(ctx, r.db, user)
}

func (r *CatalogRepository) ReplaceTaste(ctx context.Context, user uuid.UUID, next taste.Profile) (taste.Profile, error) {
	next.OnlineArtists = nil
	return r.changeTaste(ctx, user, next, false)
}

func (r *CatalogRepository) LinkTaste(ctx context.Context, user uuid.UUID, revision string, ids []string) (taste.Profile, error) {
	return r.changeTaste(ctx, user, taste.Profile{Revision: revision, OnlineArtists: ids}, true)
}

// Each mutation replaces only the snapshot the listener reviewed. Serialize the
// first insert too, without holding a transaction during file or provider I/O.
func (r *CatalogRepository) changeTaste(ctx context.Context, user uuid.UUID, next taste.Profile, linksOnly bool) (taste.Profile, error) {
	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return taste.Profile{}, fmt.Errorf("begin taste update: %w", err)
	}
	defer tx.Rollback()
	var locked uuid.UUID
	if err = tx.QueryRowContext(ctx, `SELECT id FROM users WHERE id=$1 FOR NO KEY UPDATE`, user).Scan(&locked); err != nil {
		return taste.Profile{}, fmt.Errorf("lock taste owner: %w", err)
	}
	current, err := readTaste(ctx, tx, user)
	if err != nil {
		return taste.Profile{}, err
	}
	if current.Revision != next.Revision {
		return taste.Profile{}, catalog.ErrChanged
	}
	if linksOnly {
		if len(next.OnlineArtists) > 0 {
			if err = checkUnpublishedTaste(ctx, tx, user, next.Revision); err != nil {
				return taste.Profile{}, fmt.Errorf("check taste matching consent: %w", err)
			}
		}
		if len(current.Songs) == 0 {
			return taste.Profile{}, catalog.ErrChanged
		}
		// A withdrawal must retire the reviewed revision even before the first
		// pending artist lookup has published any links.
		if len(next.OnlineArtists) > 0 && slices.Equal(current.OnlineArtists, next.OnlineArtists) {
			return current, nil
		}
		next.Songs = current.Songs
	} else if len(next.Songs) > 0 && slices.Equal(current.Songs, next.Songs) {
		return current, nil
	}
	var songs any
	if len(next.Songs) > 0 {
		raw, err := json.Marshal(next.Songs)
		if err != nil {
			return taste.Profile{}, fmt.Errorf("encode taste profile: %w", err)
		}
		songs = string(raw)
	}
	next.Revision = uuid.NewString()
	_, err = tx.ExecContext(ctx, `INSERT INTO taste_profiles(user_id,revision,songs,online_artists) VALUES ($1,$2,$3,$4)
	 ON CONFLICT (user_id) DO UPDATE SET revision=EXCLUDED.revision,songs=EXCLUDED.songs,online_artists=EXCLUDED.online_artists`, user, next.Revision, songs, pq.Array(next.OnlineArtists))
	if err != nil {
		return taste.Profile{}, fmt.Errorf("write taste profile: %w", err)
	}
	// Revoke pending publication and discard the old suggestions, not the daily quota.
	_, err = tx.ExecContext(ctx, `UPDATE release_radar_daily SET token=$3,candidates=NULL,phase='failed' WHERE user_id=$1 AND source=$2`, user, taste.DailySource, uuid.New())
	if err != nil {
		return taste.Profile{}, fmt.Errorf("invalidate taste suggestions: %w", err)
	}
	if err := tx.Commit(); err != nil {
		return taste.Profile{}, fmt.Errorf("commit taste update: %w", err)
	}
	return next, nil
}
