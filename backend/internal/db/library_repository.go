package db

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/romaji"
)

var ErrTrackAlreadyInLibrary = errors.New("track already in library")
var ErrTrackNotInLibrary = errors.New("track not in library")

type LibraryEntry struct {
	UserID  uuid.UUID
	TrackID int64
	AddedAt time.Time
}

type LibraryTrack struct {
	Track
	AddedAt               time.Time
	AnalysisStatus        sql.NullString
	AnalysisSummary       json.RawMessage
	AnalysisUpdatedAt     sql.NullTime
	IsLiked               bool
	Genre                 sql.NullString
	MembershipIncarnation string `json:"-"`
	SourceIncarnation     string `json:"-"`
}

type LibraryRepository struct {
	db                   *DB
	radioCatalog         RadioCatalog
	radioArtistAlgorithm string
	radioPool            *RadioPool
}

func NewLibraryRepository(db *DB) *LibraryRepository {
	return &LibraryRepository{db: db}
}

// GetUserLibrary retrieves tracks in a user's library with pagination, sorting, and filtering.
// Uses full-text search for search queries and window functions for efficient count.
func (r *LibraryRepository) GetUserLibrary(ctx context.Context, userID uuid.UUID, opts LibraryQueryOptions) ([]LibraryTrack, int, error) {
	if opts.Limit <= 0 {
		opts.Limit = 20
	}
	if opts.Limit > 100 {
		opts.Limit = 100
	}

	// Build query with optional search filter
	baseCondition := "ul.user_id = $1 AND (t.private_owner_id IS NULL OR t.private_owner_id = $1)"
	args := []interface{}{userID}
	argIndex := 2
	if opts.TrackID > 0 {
		baseCondition += " AND ul.track_id = $" + itoa(argIndex)
		args = append(args, opts.TrackID)
		argIndex++
	}
	// Use full-text search for search queries (sanitized; see buildPrefixTSQuery).
	searchJoin, directFirst := "", ""
	if opts.Search != "" {
		tsQuery := buildPrefixTSQuery(opts.Search)
		if tsQuery == "" {
			// The search term had no searchable lexemes (e.g. punctuation only). Return
			// no matches rather than silently dropping the filter and listing the whole
			// library — this mirrors the track/artist/release search paths.
			return []LibraryTrack{}, 0, nil
		}
		// Search covers both the canonical track text and the caller's per-user
		// metadata override (issue #344), so a renamed track is findable by either
		// its edited name or the original noisy one.
		// Matching in subqueries lets each part use its index.
		query := " @@ to_tsquery('english', $" + itoa(argIndex) + ")"
		matches := `
			SELECT id AS track_id, TRUE AS direct FROM tracks WHERE ` + searchVector(trackSearchText) + query + `
			UNION ALL
			SELECT o.track_id, TRUE FROM track_metadata_overrides o JOIN tracks t ON t.id = o.track_id
			WHERE o.user_id = $1 AND ` + searchVector("COALESCE(t.title, '') || ' ' || COALESCE(t.artist, '') || ' ' || COALESCE(t.album, '')"+
			" || ' ' || COALESCE(o.title, '') || ' ' || COALESCE(o.artist, '') || ' ' || COALESCE(o.album, '')") + query
		args = append(args, tsQuery)
		argIndex++
		if romajiQuery := romaji.Query(opts.Search, ""); romajiQuery != "" {
			param := "$" + itoa(argIndex)
			matches += `
			UNION ALL
			SELECT m.track_id, FALSE FROM (` + trackRomajiMatches(param) + `) m
			UNION ALL
			SELECT r.track_id, FALSE FROM track_romaji r
			JOIN tracks t ON t.id = r.track_id
			JOIN track_metadata_overrides o ON o.track_id = r.track_id AND o.user_id = r.user_id
			WHERE r.user_id = $1 AND r.keys @@ ` + param + `::tsquery AND r.source = ` + overrideRomajiText
			args = append(args, romajiQuery)
			argIndex++
			directFirst = "matched.direct DESC, "
		}
		searchJoin = "JOIN (SELECT track_id, bool_or(direct) AS direct FROM (" + matches + ") hits GROUP BY track_id) matched ON matched.track_id = ul.track_id"
	}

	if opts.MBVerified != nil {
		baseCondition += " AND t.mb_verified = $" + itoa(argIndex)
		args = append(args, *opts.MBVerified)
		argIndex++
	}

	// Genre filter. The literal "Unknown" is the display bucket for tracks with no
	// stored genre, so it matches rows where genre IS NULL OR genre = ''. Any other
	// value is an exact match against t.genre.
	if opts.Genre != "" {
		if opts.Genre == "Unknown" {
			baseCondition += " AND (t.genre IS NULL OR t.genre = '')"
		} else {
			baseCondition += " AND t.genre = $" + itoa(argIndex)
			args = append(args, opts.Genre)
			argIndex++
		}
	}

	// Exact-match artist/album filters back the local artist/album listing pages.
	// They match either the effective (override-applied) value or the canonical one:
	// the aggregate artist/album listings are global and stay canonical, while rows in
	// the library render the caller's edited value, so navigation from either surface
	// must land on the same tracks.
	if opts.Artist != "" {
		baseCondition += " AND (COALESCE(tmo.artist, t.artist) = $" + itoa(argIndex) + " OR t.artist = $" + itoa(argIndex) + ")"
		args = append(args, opts.Artist)
		argIndex++
	}
	if opts.Album != "" {
		baseCondition += " AND (COALESCE(tmo.album, t.album) = $" + itoa(argIndex) + " OR t.album = $" + itoa(argIndex) + ")"
		args = append(args, opts.Album)
		argIndex++
	}

	// Liked-only filter. This narrows the library listing to liked tracks; because
	// GetUserLibrary is scoped to user_library, a liked track that is not in the
	// library is intentionally not returned here. The standalone "Liked Songs"
	// collection (every favorite regardless of membership) is a separate endpoint
	// (roadmap C11b). Ordering still follows the library sort (added_at/title/artist);
	// like-time ordering via idx_track_favorites_user_created lands with that endpoint.
	if opts.Liked {
		baseCondition += " AND EXISTS (SELECT 1 FROM track_favorites tf WHERE tf.user_id = ul.user_id AND tf.track_id = t.id)"
	}

	// Determine sort order. Title/artist sort on the effective (override-applied)
	// value so an A-Z page matches what the caller actually sees on the row.
	orderBy := "ul.added_at DESC" // default
	switch opts.SortBy {
	case "added_at":
		if opts.SortOrder == "asc" {
			orderBy = "ul.added_at ASC"
		} else {
			orderBy = "ul.added_at DESC"
		}
	case "title":
		if opts.SortOrder == "desc" {
			orderBy = "COALESCE(tmo.title, t.title) DESC"
		} else {
			orderBy = "COALESCE(tmo.title, t.title) ASC"
		}
	case "artist":
		if opts.SortOrder == "desc" {
			orderBy = "COALESCE(tmo.artist, t.artist) DESC NULLS LAST"
		} else {
			orderBy = "COALESCE(tmo.artist, t.artist) ASC NULLS LAST"
		}
	case "duration":
		if opts.SortOrder == "desc" {
			orderBy = "t.duration_ms DESC NULLS LAST"
		} else {
			orderBy = "t.duration_ms ASC NULLS LAST"
		}
	}

	// Single query with window function for total count (eliminates separate COUNT query)
	// title/artist/album are read through the caller's per-user metadata override
	// (issue #344) so every library surface renders the same effective value without a
	// second response shape. The override join is user-scoped; it is display-only and
	// never reaches the MusicBrainz matcher or the identity hash.
	selectQuery := `
		SELECT t.id, t.identity_hash,
			   COALESCE(tmo.title, t.title) AS title,
			   COALESCE(tmo.artist, t.artist) AS artist,
			   COALESCE(tmo.album, t.album) AS album,
			   t.duration_ms, t.version,
			   t.mb_recording_id, t.mb_release_id, t.mb_artist_id, t.mb_verified,
			   t.source_url, t.source_type, t.storage_key, t.file_size_bytes,
			   t.codec, t.bitrate_kbps, t.sample_rate_hz, t.channels, t.content_type,
			   t.metadata_json, t.metadata_status, t.metadata_confidence, t.metadata_provenance,
			   t.cover_art_url, t.metadata_user_edited,
			   ` + overrideEdited + ` AS has_metadata_override, tmo.recording,
			   t.created_at, t.updated_at, ul.added_at, t.private_owner_id IS NOT NULL, t.source_file_hash, ul.xmin::text, t.xmin::text,
			   ta.status, COALESCE(` + analysisCompactSummaryExpression + `, '{}'::jsonb) AS analysis_summary,
			   COALESCE(` + analysisCompactOverridesExpression + `, '{}'::jsonb) AS analysis_overrides,
			   ta.updated_at AS analysis_updated_at,
			   EXISTS(SELECT 1 FROM track_favorites tf WHERE tf.user_id = ul.user_id AND tf.track_id = t.id) AS is_liked,
			   t.genre,
			   COUNT(*) OVER() as total_count
		FROM user_library ul
		JOIN tracks t ON ul.track_id = t.id
		LEFT JOIN track_analysis ta ON ta.track_id = t.id
		LEFT JOIN track_metadata_overrides tmo ON tmo.track_id = t.id AND tmo.user_id = ul.user_id
		` + searchJoin + `
		WHERE ` + baseCondition + `
		ORDER BY ` + directFirst + orderBy + `, ul.track_id ASC
		LIMIT $` + itoa(argIndex) + ` OFFSET $` + itoa(argIndex+1)

	args = append(args, opts.Limit, opts.Offset)

	rows, err := r.db.QueryContext(ctx, selectQuery, args...)
	if err != nil {
		return nil, 0, err
	}
	defer rows.Close()

	var tracks []LibraryTrack
	var total int
	rawSummaryByTrack := make(map[int64]json.RawMessage)
	rawOverridesByTrack := make(map[int64]json.RawMessage)
	for rows.Next() {
		var lt LibraryTrack
		var analysisOverrides json.RawMessage
		var recording []byte
		var metadataJSON, metadataProvenance sql.NullString
		err := rows.Scan(
			&lt.ID, &lt.IdentityHash, &lt.Title, &lt.Artist, &lt.Album, &lt.DurationMs, &lt.Version,
			&lt.MBRecordingID, &lt.MBReleaseID, &lt.MBArtistID, &lt.MBVerified,
			&lt.SourceURL, &lt.SourceType, &lt.StorageKey, &lt.FileSizeBytes,
			&lt.Codec, &lt.BitrateKbps, &lt.SampleRateHz, &lt.Channels, &lt.ContentType,
			&metadataJSON, &lt.MetadataStatus, &lt.MetadataConfidence, &metadataProvenance,
			&lt.CoverArtURL, &lt.MetadataUserEdited, &lt.HasMetadataOverride, &recording, &lt.CreatedAt, &lt.UpdatedAt, &lt.AddedAt, &lt.Private, &lt.StoredSourceSHA256, &lt.MembershipIncarnation, &lt.SourceIncarnation,
			&lt.AnalysisStatus, &lt.AnalysisSummary, &analysisOverrides, &lt.AnalysisUpdatedAt, &lt.IsLiked, &lt.Genre, &total,
		)
		if err != nil {
			return nil, 0, err
		}
		if lt.Recording, err = parseRecording(recording); err != nil {
			return nil, 0, fmt.Errorf("read the song track %d was added as: %w", lt.ID, err)
		}
		lt.MetadataJSON = rawJSONFromNullString(metadataJSON)
		lt.MetadataProvenance = rawJSONFromNullString(metadataProvenance)
		rawSummaryByTrack[lt.ID] = lt.AnalysisSummary
		rawOverridesByTrack[lt.ID] = analysisOverrides
		lt.AnalysisSummary, _ = projectCompactAnalysis(lt.AnalysisSummary, analysisOverrides)
		tracks = append(tracks, lt)
	}

	if err := rows.Err(); err != nil {
		return nil, 0, err
	}

	backfillLibrarySummariesFromAcousticBrainz(ctx, r.db, tracks, rawSummaryByTrack, rawOverridesByTrack)

	return tracks, total, nil
}

// AddTrackToLibrary adds a visible track to a user's library. Unknown and
// foreign IDs are indistinguishable, including if a stale membership exists.
func (r *LibraryRepository) AddTrackToLibrary(ctx context.Context, userID uuid.UUID, trackID int64) (*LibraryEntry, error) {
	return addTrackToLibrary(ctx, r.db, userID, trackID)
}

func addTrackToLibrary(ctx context.Context, q trackQueryRower, userID uuid.UUID, trackID int64) (*LibraryEntry, error) {
	const query = `
		WITH visible_track AS (
			SELECT id FROM tracks WHERE id = $2 AND (private_owner_id IS NULL OR private_owner_id = $1)
			  AND source_type IS DISTINCT FROM 'catalog'
		), added AS (
			INSERT INTO user_library (user_id, track_id, added_at)
			SELECT $1, id, NOW() FROM visible_track
			ON CONFLICT (user_id, track_id) DO NOTHING
			RETURNING added_at
		)
		SELECT added.added_at FROM visible_track LEFT JOIN added ON TRUE
	`
	var addedAt sql.NullTime
	err := q.QueryRowContext(ctx, query, userID, trackID).Scan(&addedAt)
	if err != nil {
		var pgErr *pq.Error
		if errors.Is(err, sql.ErrNoRows) ||
			(errors.As(err, &pgErr) && pgErr.Code == "23503" && pgErr.Table == "user_library" &&
				(pgErr.Constraint == "user_library_visible_track" || pgErr.Constraint == "user_library_track_id_fkey")) {
			// The trigger/FK can also refuse an ID removed or replaced after
			// the query snapshot. Do not disclose that race to callers.
			return nil, ErrTrackNotFound
		}
		return nil, err
	}
	if !addedAt.Valid {
		return nil, ErrTrackAlreadyInLibrary
	}
	return &LibraryEntry{UserID: userID, TrackID: trackID, AddedAt: addedAt.Time}, nil
}

// RemoveTrackFromLibrary removes a track from a user's library.
func (r *LibraryRepository) RemoveTrackFromLibrary(ctx context.Context, userID uuid.UUID, trackID int64) error {
	query := `
		DELETE FROM user_library ul USING tracks t
		WHERE ul.user_id = $1 AND ul.track_id = $2 AND t.id = ul.track_id
		  AND (t.private_owner_id IS NULL OR t.private_owner_id = $1)
	`

	result, err := r.db.ExecContext(ctx, query, userID, trackID)
	if err != nil {
		return err
	}

	rowsAffected, err := result.RowsAffected()
	if err != nil {
		return err
	}

	if rowsAffected == 0 {
		return ErrTrackNotInLibrary
	}

	return nil
}

// ExactLibraryPlayback reads membership and the complete source identity from
// one database snapshot. An opaque Library revision is not a media grant.
func (r *LibraryRepository) ExactLibraryPlayback(ctx context.Context, userID uuid.UUID, trackID int64) (*LibraryTrack, error) {
	var row LibraryTrack
	row.ID = trackID
	err := r.db.QueryRowContext(ctx, `
		SELECT ul.added_at, t.storage_key, t.file_size_bytes, t.source_file_hash,
			t.private_owner_id IS NOT NULL, t.duration_ms, t.content_type, ul.xmin::text, t.xmin::text
		FROM user_library ul JOIN tracks t ON t.id = ul.track_id
		WHERE ul.user_id = $1 AND ul.track_id = $2
		  AND (t.private_owner_id IS NULL OR t.private_owner_id = $1)
	`, userID, trackID).Scan(&row.AddedAt, &row.StorageKey, &row.FileSizeBytes,
		&row.StoredSourceSHA256, &row.Private, &row.DurationMs, &row.ContentType, &row.MembershipIncarnation, &row.SourceIncarnation)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrTrackNotInLibrary
	}
	if err != nil {
		return nil, err
	}
	return &row, nil
}

// ExactPlaybackRevision ties the displayed Library membership incarnation
// and duration to the same immutable rendition used by playback URLs. Bind
// both PostgreSQL row incarnations so a committed same-key A→B→A is not fresh.
// This is a short-lived browser token, not a persistent content identifier.
func (row LibraryTrack) ExactPlaybackRevision(userID uuid.UUID) string {
	if userID == uuid.Nil || row.ID <= 0 || row.AddedAt.IsZero() ||
		row.MembershipIncarnation == "" || row.SourceIncarnation == "" || !row.StorageKey.Valid ||
		!row.FileSizeBytes.Valid || !row.DurationMs.Valid || row.DurationMs.Int32 <= 0 {
		return ""
	}
	owner := uuid.Nil
	if row.Private {
		owner = userID
	}
	source := StoredPlaybackRevision(row.ID, row.StorageKey.String, row.StoredSourceSHA256, row.FileSizeBytes.Int64, owner)
	if source == "" {
		return ""
	}
	return fmt.Sprintf("%x", sha256.Sum256([]byte(fmt.Sprintf("library-playback/v1/%s/%s/%s/%d/%q/%q",
		userID, row.AddedAt.UTC().Format(time.RFC3339Nano), source, row.DurationMs.Int32,
		row.MembershipIncarnation, row.SourceIncarnation))))
}

// IsTrackInLibrary checks if a track is in a user's library.
func (r *LibraryRepository) IsTrackInLibrary(ctx context.Context, userID uuid.UUID, trackID int64) (bool, error) {
	query := `
		SELECT EXISTS(
			SELECT 1 FROM user_library ul JOIN tracks t ON t.id = ul.track_id
			WHERE ul.user_id = $1 AND ul.track_id = $2
			  AND (t.private_owner_id IS NULL OR t.private_owner_id = $1)
		)
	`

	var exists bool
	err := r.db.QueryRowContext(ctx, query, userID, trackID).Scan(&exists)
	if err != nil {
		return false, err
	}

	return exists, nil
}

// ExactStoredSourceInLibrary returns a unique shared track whose primary
// download source matches, or zero when no unambiguous stored match exists.
// Secondary catalog associations are not provenance for the stored audio.
func (r *LibraryRepository) ExactStoredSourceInLibrary(ctx context.Context, userID uuid.UUID, provider, sourceURL string) (int64, error) {
	var id int64
	err := r.db.QueryRowContext(ctx, `
		SELECT CASE WHEN count(*) = 1 THEN min(id) ELSE 0 END
		FROM (
			SELECT t.id
			FROM user_library ul JOIN tracks t ON t.id = ul.track_id
			WHERE ul.user_id = $1 AND t.private_owner_id IS NULL
			  AND t.source_type COLLATE "C" = $2 AND t.source_url COLLATE "C" = $3
			  AND t.file_size_bytes > 0 AND btrim(t.storage_key) <> ''
			LIMIT 2
		) stored`, userID, provider, sourceURL).Scan(&id)
	return id, err
}

// AddFavorite marks a track as liked ("Liked Songs") for a user. Idempotent:
// liking an already-liked track is a no-op success. Favorites are membership +
// timestamp only and do NOT change user_library membership.
func (r *LibraryRepository) AddFavorite(ctx context.Context, userID uuid.UUID, trackID int64) error {
	query := `
		WITH visible AS (
			SELECT id FROM tracks WHERE id = $2 AND (private_owner_id IS NULL OR private_owner_id = $1)
		), added AS (
			INSERT INTO track_favorites (user_id, track_id, created_at)
			SELECT $1, id, NOW() FROM visible
			ON CONFLICT (user_id, track_id) DO NOTHING
		)
		SELECT EXISTS (SELECT 1 FROM visible)
	`
	var visible bool
	if err := r.db.QueryRowContext(ctx, query, userID, trackID).Scan(&visible); err != nil {
		return err
	}
	if !visible {
		return ErrTrackNotFound
	}
	return nil
}

// RemoveFavorite unlikes a track for a user. Idempotent: unliking a track that
// is not liked is a no-op success. Does NOT change user_library membership.
func (r *LibraryRepository) RemoveFavorite(ctx context.Context, userID uuid.UUID, trackID int64) error {
	_, err := r.db.ExecContext(ctx,
		`DELETE FROM track_favorites WHERE user_id = $1 AND track_id = $2`, userID, trackID)
	return err
}

// IsFavorite reports whether a track is liked by a user.
func (r *LibraryRepository) IsFavorite(ctx context.Context, userID uuid.UUID, trackID int64) (bool, error) {
	var exists bool
	err := r.db.QueryRowContext(ctx,
		`SELECT EXISTS(SELECT 1 FROM track_favorites WHERE user_id = $1 AND track_id = $2)`,
		userID, trackID).Scan(&exists)
	return exists, err
}

// LibraryQueryOptions contains options for querying the user library.
type LibraryQueryOptions struct {
	TrackID    int64 // Optional exact row within this user's Library.
	Limit      int
	Offset     int
	SortBy     string // "added_at", "title", "artist", "duration"
	SortOrder  string // "asc", "desc"
	Search     string // Search query for title/artist/album
	MBVerified *bool  // Filter by MusicBrainz verification status
	Liked      bool   // When true, return only liked tracks
	Genre      string // Exact genre match; "Unknown" matches NULL/empty genre
	Artist     string // Exact artist match (local artist listing)
	Album      string // Exact album match (local album listing)
}

// itoa converts an integer to a string (simple implementation to avoid importing strconv)
func itoa(n int) string {
	if n == 0 {
		return "0"
	}
	var result []byte
	for n > 0 {
		result = append([]byte{byte('0' + n%10)}, result...)
		n /= 10
	}
	return string(result)
}
