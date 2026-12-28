package db

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/lib/pq"
)

var ErrPlaylistNotFound = errors.New("playlist not found")
var ErrPlaylistNotOwned = errors.New("playlist not owned by user")
var ErrPlaylistPublic = errors.New("playlist is public")
var ErrTrackNotInPlaylist = errors.New("track not in playlist")
var ErrTrackAlreadyInPlaylist = errors.New("track already in playlist")

type Playlist struct {
	ID          int64
	UserID      uuid.UUID
	Name        string
	Description sql.NullString
	CoverURL    sql.NullString
	IsPublic    bool
	CreatedAt   time.Time
	UpdatedAt   time.Time
}

// ListPlaylistsParams controls search, sorting, and pagination for
// GetByUserID. Sort/Order values are validated against a whitelist so callers
// can safely forward untrusted query parameters.
type ListPlaylistsParams struct {
	Query  string
	Sort   string // "name" | "track_count"; anything else falls back to updated_at
	Order  string // "asc" | "desc"; anything else falls back to the sort default
	Limit  int
	Offset int
}

type PlaylistTrack struct {
	PlaylistID int64
	TrackID    int64
	Position   int
	AddedAt    time.Time
}

type PlaylistWithTracks struct {
	Playlist
	Tracks     []Track
	TrackCount int
	DurationMs int64
}

type PlaylistRepository struct {
	db *DB
}

func NewPlaylistRepository(db *DB) *PlaylistRepository {
	return &PlaylistRepository{db: db}
}

// Create inserts a new playlist into the database.
func (r *PlaylistRepository) Create(ctx context.Context, playlist *Playlist) error {
	query := `
		INSERT INTO playlists (user_id, name, description, cover_url, is_public)
		VALUES ($1, $2, $3, $4, $5)
		RETURNING id, created_at, updated_at
	`

	err := r.db.QueryRowContext(ctx, query,
		playlist.UserID, playlist.Name, playlist.Description, playlist.CoverURL, playlist.IsPublic,
	).Scan(&playlist.ID, &playlist.CreatedAt, &playlist.UpdatedAt)

	return err
}

// GetByID retrieves a playlist by its ID.
func (r *PlaylistRepository) GetByID(ctx context.Context, id int64) (*Playlist, error) {
	query := `
		SELECT id, user_id, name, description, cover_url, is_public, created_at, updated_at
		FROM playlists
		WHERE id = $1
	`

	var p Playlist
	err := r.db.QueryRowContext(ctx, query, id).Scan(
		&p.ID, &p.UserID, &p.Name, &p.Description, &p.CoverURL, &p.IsPublic, &p.CreatedAt, &p.UpdatedAt,
	)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return nil, ErrPlaylistNotFound
		}
		return nil, err
	}

	return &p, nil
}

// GetByIDWithTracks retrieves a playlist with all its tracks in a single query.
func (r *PlaylistRepository) GetByIDWithTracks(ctx context.Context, id int64) (*PlaylistWithTracks, error) {
	// Single query to get playlist info and all tracks
	query := `
		SELECT p.id, p.user_id, p.name, p.description, p.cover_url, p.is_public, p.created_at, p.updated_at,
			   t.id, t.identity_hash, t.title, t.artist, t.album, t.duration_ms, t.version,
			   t.mb_recording_id, t.mb_release_id, t.mb_artist_id, t.mb_verified,
			   t.source_url, t.source_type, t.storage_key, t.file_size_bytes,
			   t.codec, t.bitrate_kbps, t.sample_rate_hz, t.channels, t.content_type,
			   t.metadata_json, t.metadata_provenance, t.cover_art_url,
			   ta.status, COALESCE(` + analysisCompactSummaryExpression + `, '{}'::jsonb),
			   COALESCE(` + analysisCompactOverridesExpression + `, '{}'::jsonb),
			   ta.updated_at,
			   t.created_at, t.updated_at
		FROM playlists p
		LEFT JOIN playlist_tracks pt ON p.id = pt.playlist_id
		LEFT JOIN tracks t ON pt.track_id = t.id
		  AND (t.private_owner_id IS NULL OR (NOT p.is_public AND t.private_owner_id = p.user_id))
		LEFT JOIN track_analysis ta ON ta.track_id = t.id
		WHERE p.id = $1
		ORDER BY pt.position ASC
	`

	rows, err := r.db.QueryContext(ctx, query, id)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var result *PlaylistWithTracks
	tracks := make([]Track, 0)
	var totalDuration int64

	for rows.Next() {
		var p Playlist
		var t Track
		var trackID sql.NullInt64
		// LEFT JOIN makes even NOT NULL track columns nullable. Keep those
		// values separate until trackID establishes that a track is present.
		var identityHash, title sql.NullString
		var mbVerified sql.NullBool
		var createdAt, updatedAt sql.NullTime
		var analysisOverrides json.RawMessage
		var metadataJSON, metadataProvenance sql.NullString

		err := rows.Scan(
			&p.ID, &p.UserID, &p.Name, &p.Description, &p.CoverURL, &p.IsPublic, &p.CreatedAt, &p.UpdatedAt,
			&trackID, &identityHash, &title, &t.Artist, &t.Album, &t.DurationMs, &t.Version,
			&t.MBRecordingID, &t.MBReleaseID, &t.MBArtistID, &mbVerified,
			&t.SourceURL, &t.SourceType, &t.StorageKey, &t.FileSizeBytes,
			&t.Codec, &t.BitrateKbps, &t.SampleRateHz, &t.Channels, &t.ContentType,
			&metadataJSON, &metadataProvenance, &t.CoverArtURL,
			&t.AnalysisStatus, &t.AnalysisSummary, &analysisOverrides, &t.AnalysisUpdatedAt,
			&createdAt, &updatedAt,
		)
		if err != nil {
			return nil, err
		}
		t.MetadataJSON = rawJSONFromNullString(metadataJSON)
		t.MetadataProvenance = rawJSONFromNullString(metadataProvenance)

		// Initialize playlist on first row
		if result == nil {
			result = &PlaylistWithTracks{Playlist: p}
		}

		// Add track if present (LEFT JOIN may return NULL for empty playlists)
		if trackID.Valid {
			// Do not turn a malformed present track's NULL required values
			// into valid-looking zero values while handling the absent side.
			if !identityHash.Valid || !title.Valid || !mbVerified.Valid || !createdAt.Valid || !updatedAt.Valid {
				return nil, fmt.Errorf("playlist track %d has NULL required columns", trackID.Int64)
			}
			t.ID = trackID.Int64
			t.IdentityHash = identityHash.String
			t.Title = title.String
			t.MBVerified = mbVerified.Bool
			t.CreatedAt = createdAt.Time
			t.UpdatedAt = updatedAt.Time
			t.AnalysisSummary, _ = projectCompactAnalysis(t.AnalysisSummary, analysisOverrides)
			tracks = append(tracks, t)
			if t.DurationMs.Valid {
				totalDuration += int64(t.DurationMs.Int32)
			}
		}
	}

	if err := rows.Err(); err != nil {
		return nil, err
	}

	if result == nil {
		return nil, ErrPlaylistNotFound
	}

	result.Tracks = tracks
	result.TrackCount = len(tracks)
	result.DurationMs = totalDuration

	return result, nil
}

// GetByUserID retrieves playlists for a user with optional case-insensitive
// name search and sorting. Sort and order are validated against a whitelist;
// invalid values fall back to the default (updated_at DESC).
func (r *PlaylistRepository) GetByUserID(ctx context.Context, userID uuid.UUID, params ListPlaylistsParams) ([]PlaylistWithTracks, int, error) {
	limit := params.Limit
	if limit <= 0 {
		limit = 20
	}
	if limit > 100 {
		limit = 100
	}
	offset := params.Offset
	if offset < 0 {
		offset = 0
	}

	// Resolve ORDER BY from a whitelist so untrusted query params can never be
	// concatenated into SQL. track_count aliases the aggregate expression.
	orderColumn := "p.updated_at"
	defaultDesc := true
	switch strings.ToLower(params.Sort) {
	case "name":
		orderColumn = "LOWER(p.name)"
		defaultDesc = false
	case "track_count":
		orderColumn = "track_count"
		defaultDesc = true
	}

	desc := defaultDesc
	switch strings.ToLower(params.Order) {
	case "asc":
		desc = false
	case "desc":
		desc = true
	}
	direction := "ASC"
	if desc {
		direction = "DESC"
	}

	// Single query with window function for total count (eliminates separate COUNT query).
	// $2 is the case- and accent-insensitive name filter ("" => match all).
	selectQuery := `
		SELECT p.id, p.user_id, p.name, p.description, p.cover_url, p.is_public, p.created_at, p.updated_at,
			   COALESCE(COUNT(t.id), 0) as track_count,
			   COALESCE(SUM(t.duration_ms), 0) as total_duration,
			   COUNT(*) OVER() as total_playlists
		FROM playlists p
		LEFT JOIN playlist_tracks pt ON p.id = pt.playlist_id
		LEFT JOIN tracks t ON pt.track_id = t.id
		  AND (t.private_owner_id IS NULL OR (NOT p.is_public AND t.private_owner_id = p.user_id))
		WHERE p.user_id = $1
		  AND ($2 = '' OR omp_search_fold(p.name) LIKE '%' || omp_search_fold($2) || '%')
		GROUP BY p.id
		ORDER BY ` + orderColumn + ` ` + direction + `, p.id ASC
		LIMIT $3 OFFSET $4
	`

	rows, err := r.db.QueryContext(ctx, selectQuery, userID, params.Query, limit, offset)
	if err != nil {
		return nil, 0, err
	}
	defer rows.Close()

	var playlists []PlaylistWithTracks
	var total int
	for rows.Next() {
		var p PlaylistWithTracks
		err := rows.Scan(
			&p.ID, &p.UserID, &p.Name, &p.Description, &p.CoverURL, &p.IsPublic, &p.CreatedAt, &p.UpdatedAt,
			&p.TrackCount, &p.DurationMs, &total,
		)
		if err != nil {
			return nil, 0, err
		}
		playlists = append(playlists, p)
	}

	if err := rows.Err(); err != nil {
		return nil, 0, err
	}

	return playlists, total, nil
}

// ErrPlaylistPrivateTracks is returned when a playlist containing private
// tracks is made public. Public status and track admission share the same lock.
var ErrPlaylistPrivateTracks = errors.New("playlist contains private tracks")

// PlaylistTrackUnavailableError carries the refused caller-provided ID, not any
// evidence that the track exists. The HTTP route uses its existing missing shape.
type PlaylistTrackUnavailableError struct{ TrackID int64 }

func (e PlaylistTrackUnavailableError) Error() string { return ErrTrackNotFound.Error() }
func (e PlaylistTrackUnavailableError) Unwrap() error { return ErrTrackNotFound }

// checkPlaylistTrackAdmission must run after lockPlaylistMutation.
func checkPlaylistTrackAdmission(ctx context.Context, tx *sql.Tx, playlistID int64, ids []int64) error {
	var unavailable int64
	err := tx.QueryRowContext(ctx, `
		SELECT requested.id
		FROM playlists p CROSS JOIN unnest($2::bigint[]) WITH ORDINALITY AS requested(id, ord)
		LEFT JOIN tracks t ON t.id = requested.id
		  AND (t.private_owner_id IS NULL OR (NOT p.is_public AND t.private_owner_id = p.user_id))
		WHERE p.id = $1 AND t.id IS NULL ORDER BY requested.ord LIMIT 1
	`, playlistID, pq.Array(ids)).Scan(&unavailable)
	if errors.Is(err, sql.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	return PlaylistTrackUnavailableError{TrackID: unavailable}
}

// Update updates a playlist's metadata and sharing flag.
func (r *PlaylistRepository) Update(ctx context.Context, playlist *Playlist) error {
	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := lockPlaylistMutation(ctx, tx, playlist.ID); err != nil {
		return err
	}
	if playlist.IsPublic {
		var containsPrivate bool
		if err := tx.QueryRowContext(ctx, `SELECT EXISTS (
			SELECT 1 FROM playlist_tracks pt JOIN tracks t ON t.id = pt.track_id
			WHERE pt.playlist_id = $1 AND t.private_owner_id IS NOT NULL
		)`, playlist.ID).Scan(&containsPrivate); err != nil {
			return err
		}
		if containsPrivate {
			return ErrPlaylistPrivateTracks
		}
	}
	query := `
		UPDATE playlists
		SET name = $1, description = $2, cover_url = $3, is_public = $4, updated_at = NOW()
		WHERE id = $5
		RETURNING updated_at
	`

	err = tx.QueryRowContext(ctx, query,
		playlist.Name, playlist.Description, playlist.CoverURL, playlist.IsPublic, playlist.ID,
	).Scan(&playlist.UpdatedAt)

	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return ErrPlaylistNotFound
		}
		return err
	}

	return tx.Commit()
}

// Delete removes a playlist and all its track associations.
func (r *PlaylistRepository) Delete(ctx context.Context, id int64) error {
	query := `DELETE FROM playlists WHERE id = $1`

	result, err := r.db.ExecContext(ctx, query, id)
	if err != nil {
		return err
	}

	rowsAffected, err := result.RowsAffected()
	if err != nil {
		return err
	}

	if rowsAffected == 0 {
		return ErrPlaylistNotFound
	}

	return nil
}

// AddTrackAtPosition adds a track to a playlist at a specific source-order
// position. Existing playlist membership is left intact so duplicate playlist
// imports do not reshuffle user-curated tracks.
func (r *PlaylistRepository) AddTrackAtPosition(ctx context.Context, playlistID, trackID int64, position int) error {
	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err = lockPlaylistMutation(ctx, tx, playlistID); err != nil {
		return err
	}

	if err := checkPlaylistTrackAdmission(ctx, tx, playlistID, []int64{trackID}); err != nil {
		return err
	}

	if position < 0 {
		position = 0
	}
	query := `
		INSERT INTO playlist_tracks (playlist_id, track_id, position)
		VALUES ($1, $2, $3)
		ON CONFLICT (playlist_id, track_id) DO NOTHING
	`
	result, err := tx.ExecContext(ctx, query, playlistID, trackID, position)
	if err != nil {
		// The only referenced rows here are the playlist and the track the caller
		// just resolved, so a violated reference means the playlist was deleted
		// between the caller forming its intent and this insert.
		if isForeignKeyViolation(err) {
			return ErrPlaylistNotFound
		}
		return err
	}
	rows, err := result.RowsAffected()
	if err != nil {
		return err
	}
	if rows == 0 {
		return ErrTrackAlreadyInPlaylist
	}
	_, err = tx.ExecContext(ctx, `UPDATE playlists SET updated_at = NOW() WHERE id = $1`, playlistID)
	if err != nil {
		return err
	}
	return tx.Commit()
}

// AddTracksResult reports which track IDs were newly appended to the playlist
// versus which were skipped because they were already present (or duplicated
// within the request). The union is the playlist membership with no duplicate
// rows, since the schema PK forbids duplicates.
type AddTracksResult struct {
	Added   []int64
	Skipped []int64
}

// AddTracks appends multiple tracks to a playlist in a single transaction,
// skipping any that are already members (the playlist_tracks PK forbids
// duplicate rows). It reports the added and skipped IDs rather than erroring on
// duplicates.
func (r *PlaylistRepository) AddTracks(ctx context.Context, playlistID int64, trackIDs []int64) (AddTracksResult, error) {
	return r.addTracks(ctx, playlistID, trackIDs, false)
}

// AddTracksToPrivatePlaylist requires a private destination even for shared tracks.
func (r *PlaylistRepository) AddTracksToPrivatePlaylist(ctx context.Context, playlistID int64, trackIDs []int64) (AddTracksResult, error) {
	return r.addTracks(ctx, playlistID, trackIDs, true)
}

func (r *PlaylistRepository) addTracks(ctx context.Context, playlistID int64, trackIDs []int64, requirePrivate bool) (AddTracksResult, error) {
	result := AddTracksResult{Added: []int64{}, Skipped: []int64{}}
	if len(trackIDs) == 0 {
		return result, nil
	}

	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return result, err
	}
	defer tx.Rollback()
	isPublic, err := lockPlaylistVisibility(ctx, tx, playlistID)
	if err != nil {
		return result, err
	}
	if requirePrivate && isPublic {
		return result, ErrPlaylistPublic
	}

	result, err = appendPlaylistTracksLocked(ctx, tx, playlistID, trackIDs)
	if err != nil {
		return AddTracksResult{}, err
	}
	if err := tx.Commit(); err != nil {
		return AddTracksResult{Added: []int64{}, Skipped: []int64{}}, err
	}

	return result, nil
}

// appendPlaylistTracksLocked requires the playlist visibility lock. Catalog
// Save and add uses the same position and admission rules in its transaction.
func appendPlaylistTracksLocked(ctx context.Context, tx *sql.Tx, playlistID int64, trackIDs []int64) (AddTracksResult, error) {
	result := AddTracksResult{Added: []int64{}, Skipped: []int64{}}
	if err := checkPlaylistTrackAdmission(ctx, tx, playlistID, trackIDs); err != nil {
		return result, err
	}

	// Get the next position
	var maxPosition sql.NullInt32
	posQuery := `SELECT MAX(position) FROM playlist_tracks WHERE playlist_id = $1`
	if err := tx.QueryRowContext(ctx, posQuery, playlistID).Scan(&maxPosition); err != nil {
		return result, err
	}

	nextPosition := 0
	if maxPosition.Valid {
		nextPosition = int(maxPosition.Int32) + 1
	}

	// Insert tracks one by one; RowsAffected distinguishes an insert (added)
	// from an ON CONFLICT no-op (skipped). Repeated IDs within the same request
	// also collapse to a single row and are reported as skipped after the first.
	seen := make(map[int64]bool, len(trackIDs))
	pos := nextPosition
	for _, trackID := range trackIDs {
		if seen[trackID] {
			result.Skipped = append(result.Skipped, trackID)
			continue
		}
		seen[trackID] = true

		query := `
			INSERT INTO playlist_tracks (playlist_id, track_id, position)
			VALUES ($1, $2, $3)
			ON CONFLICT (playlist_id, track_id) DO NOTHING
		`
		res, err := tx.ExecContext(ctx, query, playlistID, trackID, pos)
		if err != nil {
			// The only referenced rows are the playlist and a track the caller
			// already resolved, so a violated reference means the playlist was
			// deleted between the caller forming its intent and this insert.
			// Callers that queued work minutes earlier rely on telling that
			// apart from a genuine write failure.
			if isForeignKeyViolation(err) {
				return AddTracksResult{Added: []int64{}, Skipped: []int64{}}, ErrPlaylistNotFound
			}
			return AddTracksResult{Added: []int64{}, Skipped: []int64{}}, err
		}
		affected, err := res.RowsAffected()
		if err != nil {
			return AddTracksResult{Added: []int64{}, Skipped: []int64{}}, err
		}
		if affected > 0 {
			result.Added = append(result.Added, trackID)
			pos++
		} else {
			result.Skipped = append(result.Skipped, trackID)
		}
	}

	// Update playlist's updated_at
	if _, err := tx.ExecContext(ctx, `UPDATE playlists SET updated_at = NOW() WHERE id = $1`, playlistID); err != nil {
		return AddTracksResult{Added: []int64{}, Skipped: []int64{}}, err
	}

	return result, nil
}

// RemoveTracks removes multiple tracks from a playlist in a single transaction
// and renumbers the remaining rows so positions are contiguous starting at 0.
func (r *PlaylistRepository) RemoveTracks(ctx context.Context, playlistID int64, trackIDs []int64) error {
	if len(trackIDs) == 0 {
		return nil
	}

	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err = lockPlaylistMutation(ctx, tx, playlistID); err != nil {
		return err
	}

	deleteQuery := `DELETE FROM playlist_tracks WHERE playlist_id = $1 AND track_id = ANY($2)`
	if _, err := tx.ExecContext(ctx, deleteQuery, playlistID, pq.Array(trackIDs)); err != nil {
		return err
	}

	// Renumber remaining rows to contiguous positions starting at 0, preserving
	// their existing relative order.
	renumberQuery := `
		WITH ordered AS (
			SELECT track_id, (ROW_NUMBER() OVER (ORDER BY position ASC) - 1) AS new_position
			FROM playlist_tracks
			WHERE playlist_id = $1
		)
		UPDATE playlist_tracks pt
		SET position = ordered.new_position
		FROM ordered
		WHERE pt.playlist_id = $1
		  AND pt.track_id = ordered.track_id
		  AND pt.position <> ordered.new_position
	`
	if _, err := tx.ExecContext(ctx, renumberQuery, playlistID); err != nil {
		return err
	}

	if _, err := tx.ExecContext(ctx, `UPDATE playlists SET updated_at = NOW() WHERE id = $1`, playlistID); err != nil {
		return err
	}

	return tx.Commit()
}

// RemoveTrack removes a track from a playlist and reorders remaining tracks.
func (r *PlaylistRepository) RemoveTrack(ctx context.Context, playlistID, trackID int64) error {
	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err = lockPlaylistMutation(ctx, tx, playlistID); err != nil {
		return err
	}

	// Get the position of the track being removed
	var position int
	posQuery := `SELECT position FROM playlist_tracks WHERE playlist_id = $1 AND track_id = $2`
	err = tx.QueryRowContext(ctx, posQuery, playlistID, trackID).Scan(&position)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return ErrTrackNotInPlaylist
		}
		return err
	}

	// Delete the track
	deleteQuery := `DELETE FROM playlist_tracks WHERE playlist_id = $1 AND track_id = $2`
	_, err = tx.ExecContext(ctx, deleteQuery, playlistID, trackID)
	if err != nil {
		return err
	}

	// Reorder tracks after the removed one
	reorderQuery := `
		UPDATE playlist_tracks
		SET position = position - 1
		WHERE playlist_id = $1 AND position > $2
	`
	_, err = tx.ExecContext(ctx, reorderQuery, playlistID, position)
	if err != nil {
		return err
	}

	// Update playlist's updated_at
	_, err = tx.ExecContext(ctx, `UPDATE playlists SET updated_at = NOW() WHERE id = $1`, playlistID)
	if err != nil {
		return err
	}
	return tx.Commit()
}

// ReorderTrack moves a track to a new position within the playlist.
func (r *PlaylistRepository) ReorderTrack(ctx context.Context, playlistID, trackID int64, newPosition int) error {
	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err = lockPlaylistMutation(ctx, tx, playlistID); err != nil {
		return err
	}

	// Get the current position
	var currentPosition int
	posQuery := `SELECT position FROM playlist_tracks WHERE playlist_id = $1 AND track_id = $2`
	err = tx.QueryRowContext(ctx, posQuery, playlistID, trackID).Scan(&currentPosition)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return ErrTrackNotInPlaylist
		}
		return err
	}

	if currentPosition == newPosition {
		return nil // No change needed
	}

	// Get the max position to validate newPosition
	var maxPosition int
	maxQuery := `SELECT COALESCE(MAX(position), 0) FROM playlist_tracks WHERE playlist_id = $1`
	if err := tx.QueryRowContext(ctx, maxQuery, playlistID).Scan(&maxPosition); err != nil {
		return err
	}

	if newPosition < 0 {
		newPosition = 0
	}
	if newPosition > maxPosition {
		newPosition = maxPosition
	}

	// Shift other tracks
	if newPosition < currentPosition {
		// Moving up: shift tracks between newPosition and currentPosition down
		shiftQuery := `
			UPDATE playlist_tracks
			SET position = position + 1
			WHERE playlist_id = $1 AND position >= $2 AND position < $3
		`
		_, err = tx.ExecContext(ctx, shiftQuery, playlistID, newPosition, currentPosition)
	} else {
		// Moving down: shift tracks between currentPosition and newPosition up
		shiftQuery := `
			UPDATE playlist_tracks
			SET position = position - 1
			WHERE playlist_id = $1 AND position > $2 AND position <= $3
		`
		_, err = tx.ExecContext(ctx, shiftQuery, playlistID, currentPosition, newPosition)
	}
	if err != nil {
		return err
	}

	// Update the track's position
	updateQuery := `UPDATE playlist_tracks SET position = $1 WHERE playlist_id = $2 AND track_id = $3`
	_, err = tx.ExecContext(ctx, updateQuery, newPosition, playlistID, trackID)
	if err != nil {
		return err
	}

	// Update playlist's updated_at
	_, err = tx.ExecContext(ctx, `UPDATE playlists SET updated_at = NOW() WHERE id = $1`, playlistID)
	if err != nil {
		return err
	}
	return tx.Commit()
}

// ErrPlaylistOrderMismatch reports that a requested full ordering does not
// describe exactly the playlist's current track set.
var ErrPlaylistOrderMismatch = errors.New("playlist order does not match the playlist's tracks")

// SetTrackOrder rewrites the playlist's positions to match orderedTrackIDs
// exactly, in one transaction.
//
// ReorderTrack moves a single track in one transaction; replaying it
// once per track would leave a partially reordered playlist behind any failure
// — exactly the displayed-order/played-order desync this endpoint exists to
// prevent. The ordering must be a permutation of the playlist's current track
// set; anything else is rejected before a row is touched.
func (r *PlaylistRepository) SetTrackOrder(ctx context.Context, playlistID int64, orderedTrackIDs []int64) error {
	if len(orderedTrackIDs) == 0 {
		return ErrPlaylistOrderMismatch
	}

	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err = lockPlaylistMutation(ctx, tx, playlistID); err != nil {
		return err
	}

	// Lock the playlist's rows for the duration so a concurrent add/remove
	// cannot slip between the validation and the rewrite.
	rows, err := tx.QueryContext(
		ctx,
		`SELECT track_id FROM playlist_tracks WHERE playlist_id = $1 FOR UPDATE`,
		playlistID,
	)
	if err != nil {
		return err
	}
	defer rows.Close()

	existing := make(map[int64]bool)
	for rows.Next() {
		var trackID int64
		if err := rows.Scan(&trackID); err != nil {
			return err
		}
		existing[trackID] = true
	}
	if err := rows.Err(); err != nil {
		return err
	}

	if len(existing) == 0 {
		return ErrPlaylistNotFound
	}
	if len(existing) != len(orderedTrackIDs) {
		return ErrPlaylistOrderMismatch
	}
	seen := make(map[int64]bool, len(orderedTrackIDs))
	for _, trackID := range orderedTrackIDs {
		if !existing[trackID] || seen[trackID] {
			return ErrPlaylistOrderMismatch
		}
		seen[trackID] = true
	}

	updateQuery := `UPDATE playlist_tracks SET position = $1 WHERE playlist_id = $2 AND track_id = $3`
	for position, trackID := range orderedTrackIDs {
		if _, err := tx.ExecContext(ctx, updateQuery, position, playlistID, trackID); err != nil {
			return err
		}
	}

	if _, err := tx.ExecContext(ctx, `UPDATE playlists SET updated_at = NOW() WHERE id = $1`, playlistID); err != nil {
		return err
	}

	return tx.Commit()
}
