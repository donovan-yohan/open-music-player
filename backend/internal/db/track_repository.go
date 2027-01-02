package db

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"sort"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/download"
	"github.com/openmusicplayer/backend/internal/romaji"
	"github.com/openmusicplayer/backend/internal/textfold"
)

var ErrTrackNotFound = errors.New("track not found")
var ErrDuplicateTrack = errors.New("track with this identity hash already exists")

type trackQueryRower interface {
	QueryRowContext(context.Context, string, ...interface{}) *sql.Row
}

// trigramSearchThreshold is the minimum pg_trgm similarity() score a row must reach
// to be considered a fuzzy match. It is deliberately loose enough that a single-character
// typo of a stored title/artist still clears it, while filtering out unrelated rows. Exact
// matches score ~1.0 and therefore always rank first. Only used on the fuzzy fallback path
// (the FTS page is empty and pg_trgm is installed); the FTS path is unaffected.
const trigramSearchThreshold = 0.3

type Track struct {
	ID            int64
	IdentityHash  string
	Title         string
	Artist        sql.NullString
	Album         sql.NullString
	DurationMs    sql.NullInt32
	Version       sql.NullString
	MBRecordingID *uuid.UUID
	MBReleaseID   *uuid.UUID
	MBArtistID    *uuid.UUID
	MBVerified    bool
	SourceURL     sql.NullString
	SourceType    sql.NullString
	StorageKey    sql.NullString
	// Populated by GetByID for stored descriptors or on byte-qualified inserts.
	StoredSourceSHA256   string          `json:"-"`
	playAlongLyricSource json.RawMessage // ingestion only; never projected from a track API
	FileSizeBytes        sql.NullInt64
	Codec                sql.NullString
	BitrateKbps          sql.NullInt32
	SampleRateHz         sql.NullInt32
	Channels             sql.NullInt32
	ContentType          sql.NullString
	MetadataJSON         json.RawMessage
	MetadataStatus       sql.NullString
	MetadataConfidence   sql.NullFloat64
	MetadataProvenance   json.RawMessage
	CoverArtURL          sql.NullString
	MetadataUserEdited   bool
	// Private is populated by the exact internal GetByID read, not serialized.
	Private bool `json:"-"`
	// HasMetadataOverride is not a tracks column. It is set by the display-layer
	// merge (see track_metadata_override_repository.go) when the requesting user has
	// a per-user override for this track, so clients can render an "edited" affordance.
	// Repository reads leave it false; matcher/ingestion paths must ignore it.
	HasMetadataOverride bool
	// Recording is the catalog song the requesting user added this track as. Like
	// HasMetadataOverride it comes only from the display merge. It is not
	// evidence: verified identity is MBRecordingID with MBVerified.
	Recording         *download.Recording `json:"-"`
	AnalysisStatus    sql.NullString
	AnalysisSummary   json.RawMessage
	AnalysisUpdatedAt sql.NullTime
	CreatedAt         time.Time
	UpdatedAt         time.Time

	sharedDownload bool // take the acquisition fence before creating this track
	pendingImport  *catalog.Download
	importJob      *downloadImport
}

type Artist struct {
	Name       string
	MBArtistID *uuid.UUID
	TrackCount int
}

type Release struct {
	ID          int64
	Name        string
	Artist      string
	MBReleaseID *uuid.UUID
	CoverArtURL sql.NullString
	TrackCount  int
}

type TrackRepository struct {
	db *DB
}

func NewTrackRepository(db *DB) *TrackRepository {
	return &TrackRepository{db: db}
}

// searchMatch builds the condition and rank for a search of tracks by text, an SQL
// expression whose romaji keys carry the tsvector weight field. The query's limit
// and offset are $2 and $3. Romaji matches rank below every direct match.
func searchMatch(text, field, tsQuery, search string, limit, offset int) (match, rank string, args []interface{}) {
	vector, args := searchVector(text), []interface{}{tsQuery, limit, offset}
	match = vector + " @@ to_tsquery('english', $1)"
	rank = "ts_rank(" + vector + ", to_tsquery('english', $1))"
	if romajiQuery := romaji.Query(search, field); romajiQuery != "" {
		rank = "CASE WHEN " + match + " THEN " + rank + " ELSE 0 END"
		match = "(" + match + " OR id = ANY(ARRAY(" + trackRomajiMatches("$4") + ")))"
		args = append(args, romajiQuery)
	}
	return match, rank, args
}

// SearchRecordings searches the shared catalog by title, artist, and album.
// Private tracks, including the caller's own, belong in Library search instead.
func (r *TrackRepository) SearchRecordings(ctx context.Context, query string, limit, offset int) ([]Track, int, error) {
	if limit <= 0 {
		limit = 20
	}
	if limit > 100 {
		limit = 100
	}

	// Sanitize free-form input into a safe prefix-matching tsquery (see buildPrefixTSQuery).
	tsQuery := buildPrefixTSQuery(query)
	if tsQuery == "" {
		return []Track{}, 0, nil
	}

	match, rank, args := searchMatch(trackSearchText, "", tsQuery, query, limit, offset)

	// Single query with window function to get both results and total count
	selectQuery := `
		WITH search_results AS (
			SELECT id, identity_hash, title, artist, album, duration_ms, version,
				   mb_recording_id, mb_release_id, mb_artist_id, mb_verified,
				   source_url, source_type, storage_key, file_size_bytes,
				   codec, bitrate_kbps, sample_rate_hz, channels, content_type,
				   metadata_json, metadata_status, metadata_confidence, metadata_provenance,
				   cover_art_url, metadata_user_edited, created_at, updated_at,
				   ` + rank + ` as rank,
				   COUNT(*) OVER() as total_count
			FROM tracks
			WHERE private_owner_id IS NULL AND source_type IS DISTINCT FROM 'catalog'
				AND ` + match + `
		)
		SELECT sr.id, sr.identity_hash, sr.title, sr.artist, sr.album, sr.duration_ms, sr.version,
			   sr.mb_recording_id, sr.mb_release_id, sr.mb_artist_id, sr.mb_verified,
			   sr.source_url, sr.source_type, sr.storage_key, sr.file_size_bytes,
			   sr.codec, sr.bitrate_kbps, sr.sample_rate_hz, sr.channels, sr.content_type,
			   sr.metadata_json, sr.metadata_status, sr.metadata_confidence, sr.metadata_provenance,
			   sr.cover_art_url, sr.metadata_user_edited, sr.created_at, sr.updated_at,
			   ta.status, COALESCE(` + analysisCompactSummaryExpression + `, '{}'::jsonb),
			   COALESCE(` + analysisCompactOverridesExpression + `, '{}'::jsonb),
			   ta.updated_at,
			   sr.total_count
		FROM search_results sr
		LEFT JOIN track_analysis ta ON ta.track_id = sr.id
		ORDER BY sr.rank DESC, sr.title ASC, sr.id ASC
		LIMIT $2 OFFSET $3
	`

	rows, err := r.db.QueryContext(ctx, selectQuery, args...)
	if err != nil {
		return nil, 0, err
	}
	defer rows.Close()

	var tracks []Track
	var total int
	for rows.Next() {
		var t Track
		var analysisOverrides json.RawMessage
		var metadataJSON, metadataProvenance sql.NullString
		err := rows.Scan(
			&t.ID, &t.IdentityHash, &t.Title, &t.Artist, &t.Album, &t.DurationMs, &t.Version,
			&t.MBRecordingID, &t.MBReleaseID, &t.MBArtistID, &t.MBVerified,
			&t.SourceURL, &t.SourceType, &t.StorageKey, &t.FileSizeBytes,
			&t.Codec, &t.BitrateKbps, &t.SampleRateHz, &t.Channels, &t.ContentType,
			&metadataJSON, &t.MetadataStatus, &t.MetadataConfidence, &metadataProvenance,
			&t.CoverArtURL, &t.MetadataUserEdited, &t.CreatedAt, &t.UpdatedAt,
			&t.AnalysisStatus, &t.AnalysisSummary, &analysisOverrides, &t.AnalysisUpdatedAt, &total,
		)
		if err != nil {
			return nil, 0, err
		}
		t.MetadataJSON = rawJSONFromNullString(metadataJSON)
		t.MetadataProvenance = rawJSONFromNullString(metadataProvenance)
		t.AnalysisSummary, _ = projectCompactAnalysis(t.AnalysisSummary, analysisOverrides)
		tracks = append(tracks, t)
	}

	if err := rows.Err(); err != nil {
		return nil, 0, err
	}

	// Fuzzy fallback: when the prefix FTS page is empty and pg_trgm is available,
	// retry with a trigram similarity() match so a typo still surfaces the track. When
	// the extension is absent we return the (empty) FTS result unchanged.
	if total == 0 && r.db.TrigramEnabled {
		return r.searchRecordingsTrigram(ctx, query, limit, offset)
	}

	return tracks, total, nil
}

// searchRecordingsTrigram is the pg_trgm fuzzy fallback for SearchRecordings. It ranks
// tracks by the best similarity() across title/artist/album against the folded query
// and keeps only rows at or above trigramSearchThreshold. Callers must gate this on
// r.db.TrigramEnabled; it assumes the extension is installed.
func (r *TrackRepository) searchRecordingsTrigram(ctx context.Context, query string, limit, offset int) ([]Track, int, error) {
	q := textfold.Fold(strings.TrimSpace(query))
	if q == "" {
		return []Track{}, 0, nil
	}

	selectQuery := `
		WITH search_results AS (
			SELECT id, identity_hash, title, artist, album, duration_ms, version,
				   mb_recording_id, mb_release_id, mb_artist_id, mb_verified,
				   source_url, source_type, storage_key, file_size_bytes,
				   codec, bitrate_kbps, sample_rate_hz, channels, content_type,
				   metadata_json, metadata_status, metadata_confidence, metadata_provenance,
				   cover_art_url, metadata_user_edited, created_at, updated_at,
				   GREATEST(
					   similarity(omp_search_fold(COALESCE(title, '')), $1),
					   similarity(omp_search_fold(COALESCE(artist, '')), $1),
					   similarity(omp_search_fold(COALESCE(album, '')), $1)
				   ) as rank,
				   COUNT(*) OVER() as total_count
			FROM tracks
			WHERE private_owner_id IS NULL AND source_type IS DISTINCT FROM 'catalog'
				AND GREATEST(
					similarity(omp_search_fold(COALESCE(title, '')), $1),
					similarity(omp_search_fold(COALESCE(artist, '')), $1),
					similarity(omp_search_fold(COALESCE(album, '')), $1)
				) >= $4
		)
		SELECT sr.id, sr.identity_hash, sr.title, sr.artist, sr.album, sr.duration_ms, sr.version,
			   sr.mb_recording_id, sr.mb_release_id, sr.mb_artist_id, sr.mb_verified,
			   sr.source_url, sr.source_type, sr.storage_key, sr.file_size_bytes,
			   sr.codec, sr.bitrate_kbps, sr.sample_rate_hz, sr.channels, sr.content_type,
			   sr.metadata_json, sr.metadata_status, sr.metadata_confidence, sr.metadata_provenance,
			   sr.cover_art_url, sr.metadata_user_edited, sr.created_at, sr.updated_at,
			   ta.status, COALESCE(` + analysisCompactSummaryExpression + `, '{}'::jsonb),
			   COALESCE(` + analysisCompactOverridesExpression + `, '{}'::jsonb),
			   ta.updated_at,
			   sr.total_count
		FROM search_results sr
		LEFT JOIN track_analysis ta ON ta.track_id = sr.id
		ORDER BY sr.rank DESC, sr.title ASC, sr.id ASC
		LIMIT $2 OFFSET $3
	`

	rows, err := r.db.QueryContext(ctx, selectQuery, q, limit, offset, trigramSearchThreshold)
	if err != nil {
		return nil, 0, err
	}
	defer rows.Close()

	var tracks []Track
	var total int
	for rows.Next() {
		var t Track
		var analysisOverrides json.RawMessage
		var metadataJSON, metadataProvenance sql.NullString
		err := rows.Scan(
			&t.ID, &t.IdentityHash, &t.Title, &t.Artist, &t.Album, &t.DurationMs, &t.Version,
			&t.MBRecordingID, &t.MBReleaseID, &t.MBArtistID, &t.MBVerified,
			&t.SourceURL, &t.SourceType, &t.StorageKey, &t.FileSizeBytes,
			&t.Codec, &t.BitrateKbps, &t.SampleRateHz, &t.Channels, &t.ContentType,
			&metadataJSON, &t.MetadataStatus, &t.MetadataConfidence, &metadataProvenance,
			&t.CoverArtURL, &t.MetadataUserEdited, &t.CreatedAt, &t.UpdatedAt,
			&t.AnalysisStatus, &t.AnalysisSummary, &analysisOverrides, &t.AnalysisUpdatedAt, &total,
		)
		if err != nil {
			return nil, 0, err
		}
		t.MetadataJSON = rawJSONFromNullString(metadataJSON)
		t.MetadataProvenance = rawJSONFromNullString(metadataProvenance)
		t.AnalysisSummary, _ = projectCompactAnalysis(t.AnalysisSummary, analysisOverrides)
		tracks = append(tracks, t)
	}

	if err := rows.Err(); err != nil {
		return nil, 0, err
	}

	return tracks, total, nil
}

// SearchArtists searches artists by name, grouping and counting shared tracks only.
func (r *TrackRepository) SearchArtists(ctx context.Context, query string, limit, offset int) ([]Artist, int, error) {
	if limit <= 0 {
		limit = 20
	}
	if limit > 100 {
		limit = 100
	}

	// Sanitize free-form input into a safe prefix-matching tsquery (see buildPrefixTSQuery).
	tsQuery := buildPrefixTSQuery(query)
	if tsQuery == "" {
		return []Artist{}, 0, nil
	}

	match, rank, args := searchMatch("artist", "B", tsQuery, query, limit, offset)

	// Single query with window function for total count
	selectQuery := `
		WITH artist_results AS (
			SELECT artist, mb_artist_id, COUNT(*) as track_count,
				   ` + rank + ` as rank,
				   COUNT(*) OVER() as total_groups
			FROM tracks
			WHERE private_owner_id IS NULL AND source_type IS DISTINCT FROM 'catalog'
				AND artist IS NOT NULL
				AND ` + match + `
			GROUP BY artist, mb_artist_id
		)
		SELECT artist, mb_artist_id, track_count, total_groups
		FROM artist_results
		ORDER BY rank DESC, track_count DESC, artist ASC, mb_artist_id ASC
		LIMIT $2 OFFSET $3
	`

	rows, err := r.db.QueryContext(ctx, selectQuery, args...)
	if err != nil {
		return nil, 0, err
	}
	defer rows.Close()

	var artists []Artist
	var total int
	for rows.Next() {
		var a Artist
		err := rows.Scan(&a.Name, &a.MBArtistID, &a.TrackCount, &total)
		if err != nil {
			return nil, 0, err
		}
		artists = append(artists, a)
	}

	if err := rows.Err(); err != nil {
		return nil, 0, err
	}

	if total == 0 && r.db.TrigramEnabled {
		return r.searchArtistsTrigram(ctx, query, limit, offset)
	}

	return artists, total, nil
}

// searchArtistsTrigram is the pg_trgm fuzzy fallback for SearchArtists, ranking distinct
// artists by similarity() against the folded query. Callers must gate this on
// r.db.TrigramEnabled.
func (r *TrackRepository) searchArtistsTrigram(ctx context.Context, query string, limit, offset int) ([]Artist, int, error) {
	q := textfold.Fold(strings.TrimSpace(query))
	if q == "" {
		return []Artist{}, 0, nil
	}

	selectQuery := `
		WITH artist_results AS (
			SELECT artist, mb_artist_id, COUNT(*) as track_count,
				   MAX(similarity(omp_search_fold(artist), $1)) as rank,
				   COUNT(*) OVER() as total_groups
			FROM tracks
			WHERE private_owner_id IS NULL AND source_type IS DISTINCT FROM 'catalog'
				AND artist IS NOT NULL
				AND similarity(omp_search_fold(artist), $1) >= $4
			GROUP BY artist, mb_artist_id
		)
		SELECT artist, mb_artist_id, track_count, total_groups
		FROM artist_results
		ORDER BY rank DESC, track_count DESC, artist ASC, mb_artist_id ASC
		LIMIT $2 OFFSET $3
	`

	rows, err := r.db.QueryContext(ctx, selectQuery, q, limit, offset, trigramSearchThreshold)
	if err != nil {
		return nil, 0, err
	}
	defer rows.Close()

	var artists []Artist
	var total int
	for rows.Next() {
		var a Artist
		if err := rows.Scan(&a.Name, &a.MBArtistID, &a.TrackCount, &total); err != nil {
			return nil, 0, err
		}
		artists = append(artists, a)
	}

	if err := rows.Err(); err != nil {
		return nil, 0, err
	}

	return artists, total, nil
}

// SearchReleases searches albums/releases by name, grouping and counting shared tracks only.
func (r *TrackRepository) SearchReleases(ctx context.Context, query string, limit, offset int) ([]Release, int, error) {
	if limit <= 0 {
		limit = 20
	}
	if limit > 100 {
		limit = 100
	}

	// Sanitize free-form input into a safe prefix-matching tsquery (see buildPrefixTSQuery).
	tsQuery := buildPrefixTSQuery(query)
	if tsQuery == "" {
		return []Release{}, 0, nil
	}

	match, rank, args := searchMatch("album", "C", tsQuery, query, limit, offset)

	// Single query with window function for total count
	selectQuery := `
		WITH release_results AS (
			SELECT MIN(id) as id, album, artist, mb_release_id, MAX(cover_art_url) as cover_art_url, COUNT(*) as track_count,
				   ` + rank + ` as rank,
				   COUNT(*) OVER() as total_groups
			FROM tracks
			WHERE private_owner_id IS NULL AND source_type IS DISTINCT FROM 'catalog'
				AND album IS NOT NULL
				AND ` + match + `
			GROUP BY album, artist, mb_release_id
		)
		SELECT id, album, artist, mb_release_id, cover_art_url, track_count, total_groups
		FROM release_results
		ORDER BY rank DESC, track_count DESC, album ASC, id ASC
		LIMIT $2 OFFSET $3
	`

	rows, err := r.db.QueryContext(ctx, selectQuery, args...)
	if err != nil {
		return nil, 0, err
	}
	defer rows.Close()

	var releases []Release
	var total int
	for rows.Next() {
		var release Release
		var artist sql.NullString
		err := rows.Scan(&release.ID, &release.Name, &artist, &release.MBReleaseID, &release.CoverArtURL, &release.TrackCount, &total)
		if err != nil {
			return nil, 0, err
		}
		if artist.Valid {
			release.Artist = artist.String
		}
		releases = append(releases, release)
	}

	if err := rows.Err(); err != nil {
		return nil, 0, err
	}

	if total == 0 && r.db.TrigramEnabled {
		return r.searchReleasesTrigram(ctx, query, limit, offset)
	}

	return releases, total, nil
}

// searchReleasesTrigram is the pg_trgm fuzzy fallback for SearchReleases, ranking distinct
// albums by similarity() against the folded query. Callers must gate this on
// r.db.TrigramEnabled.
func (r *TrackRepository) searchReleasesTrigram(ctx context.Context, query string, limit, offset int) ([]Release, int, error) {
	q := textfold.Fold(strings.TrimSpace(query))
	if q == "" {
		return []Release{}, 0, nil
	}

	selectQuery := `
		WITH release_results AS (
			SELECT MIN(id) as id, album, artist, mb_release_id, MAX(cover_art_url) as cover_art_url, COUNT(*) as track_count,
				   MAX(similarity(omp_search_fold(album), $1)) as rank,
				   COUNT(*) OVER() as total_groups
			FROM tracks
			WHERE private_owner_id IS NULL AND source_type IS DISTINCT FROM 'catalog'
				AND album IS NOT NULL
				AND similarity(omp_search_fold(album), $1) >= $4
			GROUP BY album, artist, mb_release_id
		)
		SELECT id, album, artist, mb_release_id, cover_art_url, track_count, total_groups
		FROM release_results
		ORDER BY rank DESC, track_count DESC, album ASC, id ASC
		LIMIT $2 OFFSET $3
	`

	rows, err := r.db.QueryContext(ctx, selectQuery, q, limit, offset, trigramSearchThreshold)
	if err != nil {
		return nil, 0, err
	}
	defer rows.Close()

	var releases []Release
	var total int
	for rows.Next() {
		var release Release
		var artist sql.NullString
		if err := rows.Scan(&release.ID, &release.Name, &artist, &release.MBReleaseID, &release.CoverArtURL, &release.TrackCount, &total); err != nil {
			return nil, 0, err
		}
		if artist.Valid {
			release.Artist = artist.String
		}
		releases = append(releases, release)
	}

	if err := rows.Err(); err != nil {
		return nil, 0, err
	}

	return releases, total, nil
}

// GetByID retrieves a track by its ID
func (r *TrackRepository) GetByID(ctx context.Context, id int64) (*Track, error) {
	query := `
		SELECT id, identity_hash, title, artist, album, duration_ms, version,
			   mb_recording_id, mb_release_id, mb_artist_id, mb_verified,
			   source_url, source_type, storage_key, file_size_bytes,
			   codec, bitrate_kbps, sample_rate_hz, channels, content_type,
			   metadata_json, metadata_status, metadata_confidence, metadata_provenance,
			   cover_art_url, metadata_user_edited, created_at, updated_at, private_owner_id IS NOT NULL, source_file_hash
		FROM tracks
		WHERE id = $1
	`

	var t Track
	var metadataJSON, metadataProvenance sql.NullString
	err := r.db.QueryRowContext(ctx, query, id).Scan(
		&t.ID, &t.IdentityHash, &t.Title, &t.Artist, &t.Album, &t.DurationMs, &t.Version,
		&t.MBRecordingID, &t.MBReleaseID, &t.MBArtistID, &t.MBVerified,
		&t.SourceURL, &t.SourceType, &t.StorageKey, &t.FileSizeBytes,
		&t.Codec, &t.BitrateKbps, &t.SampleRateHz, &t.Channels, &t.ContentType,
		&metadataJSON, &t.MetadataStatus, &t.MetadataConfidence, &metadataProvenance,
		&t.CoverArtURL, &t.MetadataUserEdited, &t.CreatedAt, &t.UpdatedAt, &t.Private, &t.StoredSourceSHA256,
	)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return nil, ErrTrackNotFound
		}
		return nil, err
	}
	t.MetadataJSON = rawJSONFromNullString(metadataJSON)
	t.MetadataProvenance = rawJSONFromNullString(metadataProvenance)

	return &t, nil
}

// MBMatchUpdate contains the MusicBrainz match data to update
type MBMatchUpdate struct {
	MBRecordingID      *uuid.UUID
	MBReleaseID        *uuid.UUID
	MBArtistID         *uuid.UUID
	MBVerified         *bool
	ApplyMBIdentity    bool
	RespectUserEdits   bool
	MetadataJSON       json.RawMessage // For storing suggestions/provenance without replacing raw provider metadata
	MetadataStatus     string
	MetadataConfidence *float64
	// ClearMetadataConfidence explicitly clears stale confidence when a new
	// automatic match result has no current score.
	ClearMetadataConfidence bool
	MetadataProvenance      json.RawMessage
	CoverArtURL             string
	Title                   string
	Artist                  string
	Album                   string
	DurationMs              int
}

// UpdateMBMatch updates a track's MusicBrainz identifiers and verification status
func (r *TrackRepository) UpdateMBMatch(ctx context.Context, trackID int64, match *MBMatchUpdate) error {
	query := `
		UPDATE tracks
		SET mb_recording_id = CASE WHEN $15 AND (metadata_user_edited = FALSE OR $16 = FALSE) THEN $2 ELSE mb_recording_id END,
			mb_release_id = CASE WHEN $15 AND (metadata_user_edited = FALSE OR $16 = FALSE) THEN $3 ELSE mb_release_id END,
			mb_artist_id = CASE WHEN $15 AND (metadata_user_edited = FALSE OR $16 = FALSE) THEN $4 ELSE mb_artist_id END,
			mb_verified = CASE WHEN $5::boolean IS NOT NULL AND (metadata_user_edited = FALSE OR $16 = FALSE) THEN $5::boolean ELSE mb_verified END,
			metadata_json = CASE WHEN metadata_user_edited = FALSE OR $16 = FALSE THEN COALESCE(metadata_json, '{}'::jsonb) || COALESCE($6::jsonb, '{}'::jsonb) ELSE metadata_json END,
			metadata_status = CASE WHEN metadata_user_edited = FALSE OR $16 = FALSE THEN COALESCE(NULLIF($7, ''), metadata_status) ELSE metadata_status END,
			metadata_confidence = CASE
				WHEN metadata_user_edited = FALSE OR $16 = FALSE THEN
					CASE
						WHEN $17 THEN NULL
						WHEN $8::double precision IS NOT NULL THEN $8::double precision
						ELSE metadata_confidence
					END
				ELSE metadata_confidence
			END,
			metadata_provenance = CASE WHEN metadata_user_edited = FALSE OR $16 = FALSE THEN COALESCE(metadata_provenance, '{}'::jsonb) || COALESCE($9::jsonb, '{}'::jsonb) ELSE metadata_provenance END,
			cover_art_url = CASE WHEN metadata_user_edited = FALSE OR $16 = FALSE THEN COALESCE(NULLIF($10, ''), cover_art_url) ELSE cover_art_url END,
			title = CASE WHEN metadata_user_edited = FALSE OR $16 = FALSE THEN COALESCE(NULLIF($11, ''), title) ELSE title END,
			artist = CASE WHEN metadata_user_edited = FALSE OR $16 = FALSE THEN COALESCE(NULLIF($12, ''), artist) ELSE artist END,
			album = CASE WHEN metadata_user_edited = FALSE OR $16 = FALSE THEN COALESCE(NULLIF($13, ''), album) ELSE album END,
			duration_ms = CASE WHEN (metadata_user_edited = FALSE OR $16 = FALSE) AND $14 > 0 THEN $14 ELSE duration_ms END,
			updated_at = NOW()
		WHERE id = $1 AND private_owner_id IS NULL
	`

	result, err := r.db.ExecContext(ctx, query,
		trackID,
		match.MBRecordingID,
		match.MBReleaseID,
		match.MBArtistID,
		match.MBVerified,
		nullableRawJSON(match.MetadataJSON),
		match.MetadataStatus,
		match.MetadataConfidence,
		nullableRawJSON(match.MetadataProvenance),
		match.CoverArtURL,
		match.Title,
		match.Artist,
		match.Album,
		match.DurationMs,
		match.ApplyMBIdentity,
		match.RespectUserEdits,
		match.ClearMetadataConfidence,
	)
	if err != nil {
		return err
	}

	rows, err := result.RowsAffected()
	if err != nil {
		return err
	}
	if rows == 0 {
		return ErrTrackNotFound
	}

	return nil
}

func nullableRawJSON(raw json.RawMessage) any {
	if len(raw) == 0 {
		return nil
	}
	return string(raw)
}

// rawJSONFromNullString converts a scanned nullable JSONB column into a
// json.RawMessage. database/sql cannot scan SQL NULL into *json.RawMessage
// (it fails with "unsupported Scan, storing driver.Value type <nil> into type
// *json.RawMessage"), so nullable JSON columns are scanned into sql.NullString
// first; a NULL column yields nil.
func rawJSONFromNullString(s sql.NullString) json.RawMessage {
	if !s.Valid {
		return nil
	}
	return json.RawMessage(s.String)
}

// ApplyAnalysisGenreHint stores the top analyzer genre hint on a track.
// It intentionally ignores MusicBrainz data and skips user-edited tracks so
// automatic analysis cannot overwrite sticky human metadata.
func (r *TrackRepository) ApplyAnalysisGenreHint(ctx context.Context, trackID int64, summary json.RawMessage) error {
	query := `
		WITH genre_hint AS (
			SELECT LEFT(NULLIF(btrim(CASE
					WHEN jsonb_typeof(hint) = 'object' THEN hint->>'value'
					WHEN jsonb_typeof(hint) = 'string' THEN hint #>> '{}'
					ELSE ''
				END), ''), 200) AS genre
			FROM jsonb_array_elements(CASE
				WHEN jsonb_typeof($2::jsonb->'genre_hints') = 'array' THEN $2::jsonb->'genre_hints'
				ELSE '[]'::jsonb
			END) WITH ORDINALITY AS hints(hint, ordinality)
			WHERE NULLIF(btrim(CASE
					WHEN jsonb_typeof(hint) = 'object' THEN hint->>'value'
					WHEN jsonb_typeof(hint) = 'string' THEN hint #>> '{}'
					ELSE ''
				END), '') IS NOT NULL
			ORDER BY CASE
				WHEN jsonb_typeof(hint) = 'object'
					AND (hint->>'confidence') ~ '^-?([0-9]+(\.[0-9]*)?|\.[0-9]+)$'
				THEN (hint->>'confidence')::double precision
			END DESC NULLS LAST, ordinality ASC
			LIMIT 1
		)
		UPDATE tracks
		SET genre = genre_hint.genre,
			updated_at = NOW()
		FROM genre_hint
		WHERE tracks.id = $1
			AND tracks.metadata_user_edited = FALSE
			AND genre_hint.genre IS NOT NULL
			AND tracks.genre IS DISTINCT FROM genre_hint.genre
	`
	_, err := r.db.ExecContext(ctx, query, trackID, nullableRawJSON(summary))
	return err
}

// MetadataUpdate contains the metadata fields to update from MusicBrainz
type MetadataUpdate struct {
	Title      string
	Artist     string
	Album      string
	DurationMs int
}

// UpdateMetadata updates a track's metadata fields (title, artist, album, duration)
func (r *TrackRepository) UpdateMetadata(ctx context.Context, trackID int64, update *MetadataUpdate) error {
	query := `
		UPDATE tracks
		SET title = COALESCE(NULLIF($2, ''), title),
			artist = COALESCE(NULLIF($3, ''), artist),
			album = COALESCE(NULLIF($4, ''), album),
			duration_ms = CASE WHEN $5 > 0 THEN $5 ELSE duration_ms END,
			metadata_user_edited = TRUE,
			updated_at = NOW()
		WHERE id = $1
	`

	result, err := r.db.ExecContext(ctx, query,
		trackID,
		update.Title,
		update.Artist,
		update.Album,
		update.DurationMs,
	)
	if err != nil {
		return err
	}

	rows, err := result.RowsAffected()
	if err != nil {
		return err
	}
	if rows == 0 {
		return ErrTrackNotFound
	}

	return nil
}

// IsTrackVisibleTo checks numeric admission without loading any track fields.
// Shared tracks retain their existing availability without Library membership.
func (r *TrackRepository) IsTrackVisibleTo(ctx context.Context, userID uuid.UUID, trackID int64) (bool, error) {
	var visible bool
	err := r.db.QueryRowContext(ctx, `SELECT EXISTS (
		SELECT 1 FROM tracks WHERE id = $2 AND (private_owner_id IS NULL OR private_owner_id = $1)
	)`, userID, trackID).Scan(&visible)
	return visible, err
}

// GetByIdentityHash retrieves a shared track by its URL-ingest identity hash.
func (r *TrackRepository) GetByIdentityHash(ctx context.Context, identityHash string) (*Track, error) {
	return getByIdentityHash(ctx, r.db, identityHash)
}

func getByIdentityHash(ctx context.Context, queryRower trackQueryRower, identityHash string) (*Track, error) {
	query := `
		SELECT id, identity_hash, title, artist, album, duration_ms, version,
			   mb_recording_id, mb_release_id, mb_artist_id, mb_verified,
			   source_url, source_type, storage_key, file_size_bytes,
			   codec, bitrate_kbps, sample_rate_hz, channels, content_type,
			   metadata_json, metadata_status, metadata_confidence, metadata_provenance,
			   cover_art_url, metadata_user_edited, created_at, updated_at, source_file_hash
		FROM tracks
		WHERE identity_hash = $1 AND private_owner_id IS NULL
	`

	var t Track
	var metadataJSON, metadataProvenance sql.NullString
	err := queryRower.QueryRowContext(ctx, query, identityHash).Scan(
		&t.ID, &t.IdentityHash, &t.Title, &t.Artist, &t.Album, &t.DurationMs, &t.Version,
		&t.MBRecordingID, &t.MBReleaseID, &t.MBArtistID, &t.MBVerified,
		&t.SourceURL, &t.SourceType, &t.StorageKey, &t.FileSizeBytes,
		&t.Codec, &t.BitrateKbps, &t.SampleRateHz, &t.Channels, &t.ContentType,
		&metadataJSON, &t.MetadataStatus, &t.MetadataConfidence, &metadataProvenance,
		&t.CoverArtURL, &t.MetadataUserEdited, &t.CreatedAt, &t.UpdatedAt, &t.StoredSourceSHA256,
	)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return nil, ErrTrackNotFound
		}
		return nil, err
	}
	t.MetadataJSON = rawJSONFromNullString(metadataJSON)
	t.MetadataProvenance = rawJSONFromNullString(metadataProvenance)

	return &t, nil
}

// Create inserts a new track into the database.
// Returns ErrDuplicateTrack if a track with the same identity hash already exists.
func (r *TrackRepository) Create(ctx context.Context, track *Track) error {
	return createTrack(ctx, r.db, track)
}

func createTrack(ctx context.Context, queryRower trackQueryRower, track *Track) error {
	query := `
		INSERT INTO tracks (
			identity_hash, title, artist, album, duration_ms, version,
			mb_recording_id, mb_release_id, mb_artist_id, mb_verified,
			source_url, source_type, storage_key, file_size_bytes, metadata_json,
			codec, bitrate_kbps, sample_rate_hz, channels, content_type,
			metadata_status, metadata_confidence, metadata_provenance, cover_art_url, metadata_user_edited,
			source_file_hash, play_along_lyric_source
		) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18, $19, $20, COALESCE($21, 'provider'), $22, $23, $24, $25, $26, $27)
		RETURNING id, created_at, updated_at
	`

	err := queryRower.QueryRowContext(ctx, query,
		track.IdentityHash, track.Title, track.Artist, track.Album, track.DurationMs, track.Version,
		track.MBRecordingID, track.MBReleaseID, track.MBArtistID, track.MBVerified,
		track.SourceURL, track.SourceType, track.StorageKey, track.FileSizeBytes, nullableRawJSON(track.MetadataJSON),
		track.Codec, track.BitrateKbps, track.SampleRateHz, track.Channels, track.ContentType,
		track.MetadataStatus, track.MetadataConfidence, nullableRawJSON(track.MetadataProvenance), track.CoverArtURL, track.MetadataUserEdited,
		track.StoredSourceSHA256, nullableRawJSON(track.playAlongLyricSource),
	).Scan(&track.ID, &track.CreatedAt, &track.UpdatedAt)

	if err != nil {
		if isDuplicateIdentityHashError(err) {
			return ErrDuplicateTrack
		}
		return err
	}

	return nil
}

// CreateOrGet attempts to create a new track, but if a track with the same
// identity hash already exists, it returns the existing track instead.
// The second return value indicates whether a new track was created (true)
// or an existing track was returned (false).
func (r *TrackRepository) CreateOrGet(ctx context.Context, track *Track) (*Track, bool, error) {
	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return nil, false, err
	}
	defer func() { _ = tx.Rollback() }()

	// Provider eligibility can change between attempts. Resolve the job
	// before either a new shared binding or an unshared rendition lock.
	if imp := track.importJob; imp != nil {
		if original, err := imp.replay(ctx, tx); err != nil || original != nil {
			return original, false, err
		}
	}
	var legacyHashes []string
	if track.sharedDownload {
		if err := bindDownload(ctx, tx, track); err != nil {
			return nil, false, err
		}
	} else if imp := track.importJob; imp != nil {
		// No cache receipt: deduplicate only the same provider upload and
		// exact rendition. A fresh transfer can legitimately use a new key.
		track.IdentityHash = imp.renditionIdentity(track.StoredSourceSHA256)
	} else {
		// A metadata match cannot stand in for a verified upload, including
		// through promotion of a pre-versioning identity.
		legacyHashes = legacyIdentityHashes(track)
	}
	// Lock both the requested forward identity and every possible legacy
	// identity in a stable order. Two distinct provider versions can otherwise
	// both observe the same legacy row, then one UPDATE affects zero rows after
	// the other promotes it. The unique index still protects callers outside
	// this path.
	for _, identityHash := range identityHashLocks(track.IdentityHash, legacyHashes) {
		if _, err := tx.ExecContext(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, identityHash); err != nil {
			return nil, false, err
		}
	}

	existing, err := getByIdentityHash(ctx, tx, track.IdentityHash)
	if err == nil {
		if track.sharedDownload && (existing.StorageKey != track.StorageKey || existing.FileSizeBytes != track.FileSizeBytes || existing.StoredSourceSHA256 != track.StoredSourceSHA256) {
			return nil, false, errors.New("shared upload does not match stored track")
		}
		if err := track.importJob.record(ctx, tx, existing); err != nil {
			return nil, false, err
		}
		if err := tx.Commit(); err != nil {
			return nil, false, err
		}
		return existing, false, nil
	}
	if !errors.Is(err, ErrTrackNotFound) {
		return nil, false, err
	}

	for _, legacyHash := range legacyHashes {
		existing, err = getByIdentityHash(ctx, tx, legacyHash)
		if errors.Is(err, ErrTrackNotFound) {
			continue
		}
		if err != nil {
			return nil, false, err
		}
		update, err := tx.ExecContext(ctx, `
			UPDATE tracks
			SET identity_hash = $2,
				version = CASE
					WHEN metadata_user_edited OR NULLIF($4, '') IS NULL THEN version
					ELSE $4
				END,
				updated_at = NOW()
			WHERE id = $1 AND identity_hash = $3
		`, existing.ID, track.IdentityHash, legacyHash, nullableStringValue(track.Version))
		if err != nil {
			if isDuplicateIdentityHashError(err) {
				_ = tx.Rollback()
				existing, getErr := r.GetByIdentityHash(ctx, track.IdentityHash)
				return existing, false, getErr
			}
			return nil, false, err
		}
		rows, err := update.RowsAffected()
		if err != nil {
			return nil, false, err
		}
		if rows == 0 {
			// A caller outside this locking protocol may have won the forward
			// identity. Never return the legacy row as though it had been
			// promoted; re-check the requested key and otherwise continue to a
			// normal create.
			existing, err = getByIdentityHash(ctx, tx, track.IdentityHash)
			if err == nil {
				if err := tx.Commit(); err != nil {
					return nil, false, err
				}
				return existing, false, nil
			}
			if !errors.Is(err, ErrTrackNotFound) {
				return nil, false, err
			}
			break
		}
		existing.IdentityHash = track.IdentityHash
		if !existing.MetadataUserEdited && track.Version.Valid {
			existing.Version = track.Version
		}
		if err := tx.Commit(); err != nil {
			return nil, false, err
		}
		return existing, false, nil
	}

	if err := createTrack(ctx, tx, track); err != nil {
		if !track.sharedDownload && track.importJob == nil && errors.Is(err, ErrDuplicateTrack) {
			_ = tx.Rollback()
			existing, getErr := r.GetByIdentityHash(ctx, track.IdentityHash)
			return existing, false, getErr
		}
		return nil, false, err
	}
	if err := track.importJob.record(ctx, tx, track); err != nil {
		return nil, false, err
	}
	if err := tx.Commit(); err != nil {
		return nil, false, err
	}

	return track, true, nil
}

func identityHashLocks(identityHash string, legacyHashes []string) []string {
	locks := append([]string{identityHash}, legacyHashes...)
	sort.Strings(locks)
	unique := locks[:0]
	for _, lock := range locks {
		if len(unique) == 0 || unique[len(unique)-1] != lock {
			unique = append(unique, lock)
		}
	}
	return unique
}

func isDuplicateIdentityHashError(err error) bool {
	return strings.Contains(err.Error(), "duplicate key") ||
		strings.Contains(err.Error(), "unique constraint") ||
		strings.Contains(err.Error(), "idx_tracks_identity_hash")
}

func legacyIdentityHashes(track *Track) []string {
	artist := track.Artist.String
	album := track.Album.String
	durationMs := int(track.DurationMs.Int32)
	identity := ParseTrackMetadata(artist, track.Title, album, durationMs)
	identity.Title = legacyIdentityBaseTitle(track, identity.Title)
	candidates := []string{
		CalculateIdentityHash(artist, identity.Title, album, durationMs, ""),
		CalculateLegacyIdentityHash(artist, identity.Title, album, durationMs),
	}
	if identity.Version != "" {
		candidates = append(candidates, CalculateIdentityHash(artist, identity.Title, album, durationMs, identity.Version))
	}

	unique := make([]string, 0, len(candidates))
	for _, candidate := range candidates {
		if candidate == track.IdentityHash {
			continue
		}
		duplicate := false
		for _, seen := range unique {
			if candidate == seen {
				duplicate = true
				break
			}
		}
		if !duplicate {
			unique = append(unique, candidate)
		}
	}
	return unique
}

func legacyIdentityBaseTitle(track *Track, parsedBaseTitle string) string {
	if parsedBaseTitle != track.Title || !track.Version.Valid || track.Version.String == "" {
		return parsedBaseTitle
	}

	title := strings.TrimSpace(track.Title)
	if len(title) >= 3 && (strings.HasSuffix(title, ")") || strings.HasSuffix(title, "]")) {
		if opening := strings.LastIndexAny(title[:len(title)-1], "(["); opening > 0 {
			designation := strings.TrimSpace(title[opening+1 : len(title)-1])
			if NormalizeString(designation) == NormalizeString(track.Version.String) {
				return strings.TrimSpace(title[:opening])
			}
		}
	}

	if dash := strings.LastIndex(title, " - "); dash > 0 {
		if NormalizeString(title[dash+3:]) == NormalizeString(track.Version.String) {
			return strings.TrimSpace(title[:dash])
		}
	}
	return parsedBaseTitle
}

func nullableStringValue(value sql.NullString) string {
	if !value.Valid {
		return ""
	}
	return value.String
}

// CreateTrackFromMetadata creates a track from raw metadata, handling normalization
// and identity hash calculation automatically. Returns the created or existing track.
func (r *TrackRepository) CreateTrackFromMetadata(ctx context.Context, artist, title, album string, durationMs int, opts ...TrackOption) (*Track, bool, error) {
	track := buildTrackFromMetadata(artist, title, album, durationMs, opts...)
	return r.CreateOrGet(ctx, track)
}

func buildTrackFromMetadata(artist, title, album string, durationMs int, opts ...TrackOption) *Track {
	// Parse metadata and extract version
	identity := ParseTrackMetadata(artist, title, album, durationMs)

	// Keep the provider/display title intact while hashing its normalized base
	// title and explicit version. A remix must remain readable as a remix, and
	// must not deduplicate onto its original recording.
	track := &Track{
		Title:      title,
		Artist:     sql.NullString{String: artist, Valid: artist != ""},
		Album:      sql.NullString{String: album, Valid: album != ""},
		DurationMs: sql.NullInt32{Int32: int32(durationMs), Valid: durationMs > 0},
		Version:    sql.NullString{String: identity.Version, Valid: identity.Version != ""},
	}

	// Apply optional fields
	for _, opt := range opts {
		opt(track)
	}
	version := identity.Version
	if track.Version.Valid {
		version = track.Version.String
	}
	track.Version = sql.NullString{String: version, Valid: version != ""}
	identity.Title = legacyIdentityBaseTitle(track, identity.Title)
	track.IdentityHash = CalculateIdentityHash(artist, identity.Title, album, durationMs, version)

	return track
}

// TrackOption is a functional option for configuring a track during creation.
type TrackOption func(*Track)

// WithMusicBrainzIDs sets MusicBrainz IDs on the track.
func WithMusicBrainzIDs(recordingID, releaseID, artistID *uuid.UUID) TrackOption {
	return func(t *Track) {
		t.MBRecordingID = recordingID
		t.MBReleaseID = releaseID
		t.MBArtistID = artistID
		if recordingID != nil || releaseID != nil || artistID != nil {
			t.MBVerified = true
		}
	}
}

// WithVersion preserves a provider-derived version when creating a track.
func WithVersion(version string) TrackOption {
	return func(t *Track) {
		version = strings.TrimSpace(version)
		t.Version = sql.NullString{String: version, Valid: version != ""}
	}
}

// WithSource sets the source URL and type on the track.
func WithSource(sourceURL, sourceType string) TrackOption {
	return func(t *Track) {
		t.SourceURL = sql.NullString{String: sourceURL, Valid: sourceURL != ""}
		t.SourceType = sql.NullString{String: sourceType, Valid: sourceType != ""}
	}
}

// WithStorage sets the storage key and file size on the track.
func WithStorage(storageKey string, fileSizeBytes int64) TrackOption {
	return func(t *Track) {
		t.StorageKey = sql.NullString{String: storageKey, Valid: storageKey != ""}
		t.FileSizeBytes = sql.NullInt64{Int64: fileSizeBytes, Valid: fileSizeBytes > 0}
	}
}

// WithDownloadStorage binds the digest to the newly uploaded object in the
// track insert. A dedupe winner keeps all its existing source facts.
func WithDownloadStorage(key, digest string, size int64) TrackOption {
	return func(t *Track) {
		WithStorage(key, size)(t)
		t.StoredSourceSHA256 = digest
	}
}

// WithSharedDownload marks a processor receipt, never an arbitrary upload.
func WithSharedDownload() TrackOption {
	return func(t *Track) { t.sharedDownload = true }
}

// WithPendingImport publishes a verified first write only with its durable track.
func WithPendingImport(d catalog.Download) TrackOption {
	return func(t *Track) {
		t.sharedDownload = true
		t.pendingImport = &d
	}
}

// WithAudioQuality stores immutable facts probed from the single stored artifact.
func WithAudioQuality(codec string, bitrateKbps, sampleRateHz, channels int, contentType string) TrackOption {
	return func(t *Track) {
		t.Codec = sql.NullString{String: codec, Valid: codec != ""}
		t.BitrateKbps = sql.NullInt32{Int32: int32(bitrateKbps), Valid: bitrateKbps > 0}
		t.SampleRateHz = sql.NullInt32{Int32: int32(sampleRateHz), Valid: sampleRateHz > 0}
		t.Channels = sql.NullInt32{Int32: int32(channels), Valid: channels > 0}
		t.ContentType = sql.NullString{String: contentType, Valid: contentType != ""}
	}
}

// UpdateAudioQuality persists facts probed from the stored artifact.
func (r *TrackRepository) UpdateAudioQuality(ctx context.Context, trackID int64, codec string, bitrateKbps, sampleRateHz, channels int, contentType string) error {
	result, err := r.db.ExecContext(ctx, `
		UPDATE tracks
		SET codec = NULLIF($2, ''),
			bitrate_kbps = NULLIF($3, 0),
			sample_rate_hz = NULLIF($4, 0),
			channels = NULLIF($5, 0),
			content_type = NULLIF($6, ''),
			updated_at = NOW()
		WHERE id = $1
	`, trackID, codec, bitrateKbps, sampleRateHz, channels, contentType)
	if err != nil {
		return err
	}
	rows, err := result.RowsAffected()
	if err != nil {
		return err
	}
	if rows == 0 {
		return ErrTrackNotFound
	}
	return nil
}

// GetSourceFileHash returns the recorded content identity of the bytes stored at
// a track's storage_key, or the empty string when it has never been recorded.
//
// It is deliberately a single-column read rather than a field on Track: the hash
// is only meaningful to derived-artifact staleness (track_stems), and putting it
// on the shared struct would mean threading a column nothing else reads through
// every track SELECT in the schema.
func (r *TrackRepository) GetSourceFileHash(ctx context.Context, trackID int64) (string, error) {
	var hash string
	err := r.db.QueryRowContext(ctx, `SELECT source_file_hash FROM tracks WHERE id = $1`, trackID).Scan(&hash)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return "", ErrTrackNotFound
		}
		return "", err
	}
	return hash, nil
}

// ReconcileSourceFileHash records the content identity of a track's stored audio
// and reports what was there before.
//
// changed is true only when a DIFFERENT non-empty hash was already recorded,
// which is the "the audio under this track was replaced" signal: every artifact
// derived from the previous bytes is invalid. Filling in a previously unknown
// hash (the hash-on-first-separation backfill) is not a change, because nothing
// was ever derived from a contradicting identity.
//
// Callers must only pass the hash of the bytes actually reachable at the track's
// storage_key. Recording a hash for bytes stored elsewhere would silently
// invalidate a correct artifact set.
//
// updated_at is deliberately left alone: this is derived-artifact bookkeeping,
// not an edit to the track, and updated_at is the fairness tiebreaker the
// maintenance sweeps order by.
func (r *TrackRepository) ReconcileSourceFileHash(ctx context.Context, trackID int64, sourceFileHash string) (previous string, changed bool, err error) {
	if strings.TrimSpace(sourceFileHash) == "" {
		return "", false, errors.New("source file hash is required")
	}
	// The CTE reads the prior value under a row lock before the UPDATE writes the
	// new one, so concurrent reconciles serialize and exactly one of them can
	// observe (and act on) a replacement.
	err = r.db.QueryRowContext(ctx, `
		WITH previous AS (
			SELECT id, source_file_hash FROM tracks WHERE id = $1 FOR UPDATE
		)
		UPDATE tracks
		SET source_file_hash = $2
		FROM previous
		WHERE tracks.id = previous.id
		  AND tracks.source_file_hash IS DISTINCT FROM $2
		RETURNING previous.source_file_hash
	`, trackID, sourceFileHash).Scan(&previous)
	if errors.Is(err, sql.ErrNoRows) {
		// Either the track is gone or the hash already matches. Distinguish the
		// two so a missing track is never reported as an agreeing hash.
		existing, getErr := r.GetSourceFileHash(ctx, trackID)
		if getErr != nil {
			return "", false, getErr
		}
		return existing, false, nil
	}
	if err != nil {
		return "", false, err
	}
	return previous, previous != "", nil
}

// MarkAudioQualityProbeAttempt moves a failed artifact to the end of the
// maintenance queue so one corrupt object cannot starve later rows.
func (r *TrackRepository) MarkAudioQualityProbeAttempt(ctx context.Context, trackID int64) error {
	_, err := r.db.ExecContext(ctx, `
		UPDATE tracks
		SET audio_quality_probe_attempted_at = NOW()
		WHERE id = $1
	`, trackID)
	return err
}

// WithMetadata sets additional metadata JSON on the track.
func WithMetadata(metadata json.RawMessage) TrackOption {
	return func(t *Track) {
		t.MetadataJSON = metadata
	}
}

// WithMetadataEnrichment sets deterministic/enrichment metadata on the track.
func WithMetadataEnrichment(status string, confidence *float64, provenance json.RawMessage, coverArtURL string) TrackOption {
	return func(t *Track) {
		t.MetadataStatus = sql.NullString{String: status, Valid: status != ""}
		if confidence != nil {
			t.MetadataConfidence = sql.NullFloat64{Float64: *confidence, Valid: true}
		}
		t.MetadataProvenance = provenance
		t.CoverArtURL = sql.NullString{String: coverArtURL, Valid: coverArtURL != ""}
	}
}

// GetUnverifiedTracks returns tracks without MB verification for batch processing
func (r *TrackRepository) GetUnverifiedTracks(ctx context.Context, limit, offset int) ([]Track, int, error) {
	if limit <= 0 {
		limit = 20
	}
	if limit > 100 {
		limit = 100
	}

	countQuery := `SELECT COUNT(*) FROM tracks WHERE mb_verified = FALSE AND private_owner_id IS NULL`
	var total int
	if err := r.db.QueryRowContext(ctx, countQuery).Scan(&total); err != nil {
		return nil, 0, err
	}

	selectQuery := `
		SELECT id, identity_hash, title, artist, album, duration_ms, version,
			   mb_recording_id, mb_release_id, mb_artist_id, mb_verified,
			   source_url, source_type, storage_key, file_size_bytes,
			   metadata_json, metadata_status, metadata_confidence, metadata_provenance,
			   cover_art_url, metadata_user_edited, created_at, updated_at
		FROM tracks
		WHERE mb_verified = FALSE AND private_owner_id IS NULL
		ORDER BY created_at DESC
		LIMIT $1 OFFSET $2
	`

	rows, err := r.db.QueryContext(ctx, selectQuery, limit, offset)
	if err != nil {
		return nil, 0, err
	}
	defer rows.Close()

	var tracks []Track
	for rows.Next() {
		var t Track
		var metadataJSON, metadataProvenance sql.NullString
		err := rows.Scan(
			&t.ID, &t.IdentityHash, &t.Title, &t.Artist, &t.Album, &t.DurationMs, &t.Version,
			&t.MBRecordingID, &t.MBReleaseID, &t.MBArtistID, &t.MBVerified,
			&t.SourceURL, &t.SourceType, &t.StorageKey, &t.FileSizeBytes,
			&metadataJSON, &t.MetadataStatus, &t.MetadataConfidence, &metadataProvenance,
			&t.CoverArtURL, &t.MetadataUserEdited, &t.CreatedAt, &t.UpdatedAt,
		)
		if err != nil {
			return nil, 0, err
		}
		t.MetadataJSON = rawJSONFromNullString(metadataJSON)
		t.MetadataProvenance = rawJSONFromNullString(metadataProvenance)
		tracks = append(tracks, t)
	}

	if err := rows.Err(); err != nil {
		return nil, 0, err
	}

	return tracks, total, nil
}

func (r *TrackRepository) GetMaintenanceCandidates(ctx context.Context, includeMetadata, includeAnalysis bool, staleAfter time.Duration, limit int) ([]Track, error) {
	if limit <= 0 {
		limit = 50
	}
	if limit > 200 {
		limit = 200
	}
	if staleAfter <= 0 {
		staleAfter = 30 * time.Minute
	}

	query := `
		SELECT t.id, t.identity_hash, t.title, t.artist, t.album, t.duration_ms, t.version,
			   t.mb_recording_id, t.mb_release_id, t.mb_artist_id, t.mb_verified,
			   t.source_url, t.source_type, t.storage_key, t.file_size_bytes,
			   t.codec, t.bitrate_kbps, t.sample_rate_hz, t.channels, t.content_type,
			   COALESCE(t.metadata_json, '{}'::jsonb), t.metadata_status, t.metadata_confidence,
			   COALESCE(t.metadata_provenance, '{}'::jsonb),
			   t.cover_art_url, t.metadata_user_edited, t.created_at, t.updated_at
		FROM tracks t
		LEFT JOIN track_analysis ta ON ta.track_id = t.id
		WHERE t.private_owner_id IS NULL AND ((
			$1::boolean
			AND t.mb_verified = FALSE
			AND t.metadata_user_edited = FALSE
			AND COALESCE(t.metadata_status, 'provider') IN ('provider', 'cleaned', 'failed', 'no_match', 'suggested')
		) OR (
			$2::boolean
			AND t.storage_key IS NOT NULL
			AND (
				ta.track_id IS NULL
				OR ta.status = 'failed'
				OR ta.status = 'stale'
				OR (ta.status IN ('pending', 'analyzing') AND ta.updated_at < NOW() - ($3::bigint * INTERVAL '1 second'))
			)
		))
		-- Interrupted analysis first, longest wait first. A song that was just
		-- dropped goes to the back, so songs that keep dropping hide nothing.
		ORDER BY CASE
				WHEN $2::boolean AND (ta.status = 'stale'
					OR (ta.status IN ('pending', 'analyzing')
						AND ta.updated_at < NOW() - ($3::bigint * INTERVAL '1 second')))
				THEN ta.updated_at
			 END ASC NULLS LAST,
		         t.updated_at ASC, t.id ASC
		LIMIT $4
	`

	rows, err := r.db.QueryContext(ctx, query, includeMetadata, includeAnalysis, int64(staleAfter.Seconds()), limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var tracks []Track
	for rows.Next() {
		var t Track
		if err := rows.Scan(
			&t.ID, &t.IdentityHash, &t.Title, &t.Artist, &t.Album, &t.DurationMs, &t.Version,
			&t.MBRecordingID, &t.MBReleaseID, &t.MBArtistID, &t.MBVerified,
			&t.SourceURL, &t.SourceType, &t.StorageKey, &t.FileSizeBytes,
			&t.Codec, &t.BitrateKbps, &t.SampleRateHz, &t.Channels, &t.ContentType,
			&t.MetadataJSON, &t.MetadataStatus, &t.MetadataConfidence, &t.MetadataProvenance,
			&t.CoverArtURL, &t.MetadataUserEdited, &t.CreatedAt, &t.UpdatedAt,
		); err != nil {
			return nil, err
		}
		tracks = append(tracks, t)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return tracks, nil
}

// GetAudioQualityMaintenanceCandidates returns a bounded, stable batch of
// stored artifacts whose ffprobe facts have not been fully persisted.
func (r *TrackRepository) GetAudioQualityMaintenanceCandidates(ctx context.Context, limit int) ([]Track, error) {
	if limit <= 0 {
		limit = 50
	}
	if limit > 200 {
		limit = 200
	}
	rows, err := r.db.QueryContext(ctx, `
		SELECT id, identity_hash, title, artist, album, duration_ms, version,
			   mb_recording_id, mb_release_id, mb_artist_id, mb_verified,
			   source_url, source_type, storage_key, file_size_bytes,
			   codec, bitrate_kbps, sample_rate_hz, channels, content_type,
			   COALESCE(metadata_json, '{}'::jsonb), metadata_status, metadata_confidence,
			   COALESCE(metadata_provenance, '{}'::jsonb),
			   cover_art_url, metadata_user_edited, created_at, updated_at
		FROM tracks
		WHERE private_owner_id IS NULL AND storage_key IS NOT NULL
		  AND btrim(storage_key) <> ''
		  AND (
			  NULLIF(btrim(codec), '') IS NULL OR COALESCE(bitrate_kbps, 0) <= 0
			  OR COALESCE(sample_rate_hz, 0) <= 0 OR COALESCE(channels, 0) <= 0
			  OR NULLIF(btrim(content_type), '') IS NULL
		  )
		ORDER BY audio_quality_probe_attempted_at ASC NULLS FIRST, id ASC
		LIMIT $1
	`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	tracks := make([]Track, 0, limit)
	for rows.Next() {
		var track Track
		if err := rows.Scan(
			&track.ID, &track.IdentityHash, &track.Title, &track.Artist, &track.Album, &track.DurationMs, &track.Version,
			&track.MBRecordingID, &track.MBReleaseID, &track.MBArtistID, &track.MBVerified,
			&track.SourceURL, &track.SourceType, &track.StorageKey, &track.FileSizeBytes,
			&track.Codec, &track.BitrateKbps, &track.SampleRateHz, &track.Channels, &track.ContentType,
			&track.MetadataJSON, &track.MetadataStatus, &track.MetadataConfidence, &track.MetadataProvenance,
			&track.CoverArtURL, &track.MetadataUserEdited, &track.CreatedAt, &track.UpdatedAt,
		); err != nil {
			return nil, err
		}
		tracks = append(tracks, track)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return tracks, nil
}
