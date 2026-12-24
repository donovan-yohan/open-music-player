package db

import (
	"context"
	"database/sql"
	"errors"
	"fmt"

	"github.com/google/uuid"
	"github.com/lib/pq"
)

const (
	// trackRomajiText and overrideRomajiText are the names a stored key row was
	// made from. Comparing them with the current names is what makes a renamed
	// track's old keys stop matching at once, and be redone.
	trackRomajiText    = `concat(t.title, E'\n', t.artist, E'\n', t.album)`
	overrideRomajiText = `concat(t.title, E'\n', t.artist, E'\n', t.album, E'\n', o.title, E'\n', o.artist, E'\n', o.album)`

	hasJapanesePattern = `'[ぁ-ゖァ-ヺｦ-ﾝ々㐀-䶿一-鿿]'`
)

// trackRomajiMatches selects the tracks whose own names match a romaji.Query
// bound to param. Callers still apply their own visibility filter.
func trackRomajiMatches(param string) string {
	return `SELECT r.track_id FROM track_romaji r JOIN tracks t ON t.id = r.track_id
		WHERE r.user_id IS NULL AND r.keys @@ ` + param + `::tsquery AND r.source = ` + trackRomajiText
}

// RomajiText is one row of names waiting for romaji search keys. UserID is set
// for a user's metadata override, whose keys cover the track's own names too.
type RomajiText struct {
	TrackID              int64
	UserID               uuid.NullUUID
	Title, Artist, Album []string
	source               string
}

// RomajiRepository stores romaji search keys. They live outside tracks because
// writing to a track row changes the xmin that playback revisions depend on.
type RomajiRepository struct {
	db *DB
}

func NewRomajiRepository(db *DB) *RomajiRepository {
	return &RomajiRepository{db: db}
}

// Pending returns Japanese names with no keys, and rows whose keys were made from
// other names or by another version.
func (r *RomajiRepository) Pending(ctx context.Context, version, limit int) ([]RomajiText, error) {
	rows, err := r.db.QueryContext(ctx, `
		SELECT t.id, NULL::uuid, ARRAY[t.title], ARRAY[t.artist], ARRAY[t.album], `+trackRomajiText+`
		FROM tracks t
		LEFT JOIN track_romaji r ON r.track_id = t.id AND r.user_id IS NULL
		WHERE (r.track_id IS NOT NULL OR `+trackRomajiText+` ~ `+hasJapanesePattern+`)
		  AND (r.version IS DISTINCT FROM $1 OR r.source <> `+trackRomajiText+`)
		UNION ALL
		SELECT t.id, o.user_id, ARRAY[t.title, o.title], ARRAY[t.artist, o.artist], ARRAY[t.album, o.album], `+overrideRomajiText+`
		FROM track_metadata_overrides o
		JOIN tracks t ON t.id = o.track_id
		LEFT JOIN track_romaji r ON r.track_id = o.track_id AND r.user_id = o.user_id
		WHERE (r.track_id IS NOT NULL OR `+overrideRomajiText+` ~ `+hasJapanesePattern+`)
		  AND (r.version IS DISTINCT FROM $1 OR r.source <> `+overrideRomajiText+`)
		LIMIT $2`, version, limit)
	if err != nil {
		return nil, fmt.Errorf("list names without romaji keys: %w", err)
	}
	defer rows.Close()

	var pending []RomajiText
	for rows.Next() {
		var row RomajiText
		var names [3][]sql.NullString
		if err := rows.Scan(&row.TrackID, &row.UserID, pq.Array(&names[0]), pq.Array(&names[1]), pq.Array(&names[2]), &row.source); err != nil {
			return nil, fmt.Errorf("scan names without romaji keys: %w", err)
		}
		row.Title, row.Artist, row.Album = presentStrings(names[0]), presentStrings(names[1]), presentStrings(names[2])
		pending = append(pending, row)
	}
	return pending, rows.Err()
}

// Save stores the keys for the names Pending returned. If those names changed in
// the meantime the row stays pending, and a deleted track or override is skipped.
func (r *RomajiRepository) Save(ctx context.Context, row RomajiText, version int, keys string) error {
	_, err := r.db.ExecContext(ctx, `
		INSERT INTO track_romaji (track_id, user_id, source, version, keys)
		VALUES ($1, $2, $3, $4, $5::tsvector)
		ON CONFLICT (track_id, user_id) DO UPDATE
		SET source = EXCLUDED.source, version = EXCLUDED.version, keys = EXCLUDED.keys`,
		row.TrackID, row.UserID, row.source, version, keys)
	var pgErr *pq.Error
	if errors.As(err, &pgErr) && pgErr.Code == "23503" {
		return nil
	}
	if err != nil {
		return fmt.Errorf("save romaji keys: %w", err)
	}
	return nil
}

func presentStrings(values []sql.NullString) []string {
	var present []string
	for _, value := range values {
		if value.Valid {
			present = append(present, value.String)
		}
	}
	return present
}
