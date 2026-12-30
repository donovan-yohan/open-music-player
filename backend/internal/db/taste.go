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
	var youtube, spotify []byte
	err := q.QueryRowContext(ctx, `SELECT revision,songs,spotify_songs,online_artists FROM taste_profiles WHERE user_id=$1`, user).
		Scan(&p.Revision, &youtube, &spotify, pq.Array(&p.OnlineArtists))
	if errors.Is(err, sql.ErrNoRows) {
		return taste.Profile{Revision: taste.NoRevision}, nil
	}
	if err != nil {
		return taste.Profile{}, fmt.Errorf("read taste profile: %w", err)
	}
	if youtube != nil {
		if err := json.Unmarshal(youtube, &p.Imports.YouTube); err != nil {
			return taste.Profile{}, fmt.Errorf("decode YouTube import: %w", err)
		}
	}
	if spotify != nil {
		if err := json.Unmarshal(spotify, &p.Imports.Spotify); err != nil {
			return taste.Profile{}, fmt.Errorf("decode Spotify import: %w", err)
		}
	}
	p.Songs = p.Imports.Combined()
	return p, nil
}

func (r *CatalogRepository) Taste(ctx context.Context, user uuid.UUID) (taste.Profile, error) {
	return readTaste(ctx, r.db, user)
}

func (r *CatalogRepository) ReplaceTaste(ctx context.Context, user uuid.UUID, revision string, source taste.Source, songs []taste.Song) (taste.Profile, error) {
	return r.changeTaste(ctx, user, revision, func(_ *sql.Tx, p *taste.Profile) (bool, error) {
		var target *[]taste.Song
		switch source {
		case taste.YouTube:
			target = &p.Imports.YouTube
		case taste.Spotify:
			target = &p.Imports.Spotify
		default:
			return false, catalog.ErrInvalid
		}
		if len(songs) > 0 && slices.Equal(*target, songs) {
			return false, nil
		}
		*target = songs
		p.Songs = p.Imports.Combined()
		p.OnlineArtists = nil
		return true, nil
	})
}

func (r *CatalogRepository) LinkTaste(ctx context.Context, user uuid.UUID, revision string, ids []string) (taste.Profile, error) {
	return r.changeTaste(ctx, user, revision, func(tx *sql.Tx, p *taste.Profile) (bool, error) {
		if len(p.Songs) == 0 {
			return false, catalog.ErrChanged
		}
		if len(ids) > 0 {
			if err := checkUnpublishedTaste(ctx, tx, user, revision); err != nil {
				return false, fmt.Errorf("check taste matching consent: %w", err)
			}
			if slices.Equal(p.OnlineArtists, ids) {
				return false, nil
			}
		}
		// Withdrawal also retires a lookup that hasn't published links yet.
		p.OnlineArtists = ids
		return true, nil
	})
}

func encodeSelection(songs []taste.Song) (any, error) {
	if len(songs) == 0 {
		return nil, nil
	}
	data, err := json.Marshal(songs)
	if err != nil {
		return nil, fmt.Errorf("encode taste selection: %w", err)
	}
	return string(data), nil
}

// Each mutation replaces only the snapshot the listener reviewed. Serialize the
// first insert too, without holding a transaction during file or provider I/O.
func (r *CatalogRepository) changeTaste(ctx context.Context, user uuid.UUID, revision string, edit func(*sql.Tx, *taste.Profile) (bool, error)) (taste.Profile, error) {
	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return taste.Profile{}, fmt.Errorf("begin taste update: %w", err)
	}
	defer tx.Rollback()
	var locked uuid.UUID
	if err = tx.QueryRowContext(ctx, `SELECT id FROM users WHERE id=$1 FOR NO KEY UPDATE`, user).Scan(&locked); err != nil {
		return taste.Profile{}, fmt.Errorf("lock taste owner: %w", err)
	}
	next, err := readTaste(ctx, tx, user)
	if err != nil {
		return taste.Profile{}, err
	}
	if next.Revision != revision {
		return taste.Profile{}, catalog.ErrChanged
	}
	changed, err := edit(tx, &next)
	if err != nil {
		return taste.Profile{}, err
	}
	if !changed {
		return next, nil
	}
	youtube, err := encodeSelection(next.Imports.YouTube)
	if err != nil {
		return taste.Profile{}, err
	}
	spotify, err := encodeSelection(next.Imports.Spotify)
	if err != nil {
		return taste.Profile{}, err
	}
	next.Revision = uuid.NewString()
	_, err = tx.ExecContext(ctx, `INSERT INTO taste_profiles(user_id,revision,songs,spotify_songs,online_artists) VALUES ($1,$2,$3,$4,$5)
	 ON CONFLICT (user_id) DO UPDATE SET revision=EXCLUDED.revision,songs=EXCLUDED.songs,
	 spotify_songs=EXCLUDED.spotify_songs,online_artists=EXCLUDED.online_artists`, user, next.Revision, youtube, spotify, pq.Array(next.OnlineArtists))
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
