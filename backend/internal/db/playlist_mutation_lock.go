package db

import (
	"context"
	"database/sql"
	"errors"
)

// All ordinary membership writers share snapshot acceptance's playlist lock.
func lockPlaylistMutation(ctx context.Context, tx *sql.Tx, id int64) error {
	_, err := lockPlaylistVisibility(ctx, tx, id)
	return err
}

// Read the visibility of the version we actually locked, including any publication we waited for.
func lockPlaylistVisibility(ctx context.Context, tx *sql.Tx, id int64) (isPublic bool, err error) {
	err = tx.QueryRowContext(ctx, `SELECT is_public FROM playlists WHERE id=$1 FOR UPDATE`, id).Scan(&isPublic)
	if errors.Is(err, sql.ErrNoRows) {
		return false, ErrPlaylistNotFound
	}
	return isPublic, err
}
