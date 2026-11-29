package db

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/storage"
)

const PlayAlongChartMaxBytes = 256 << 10

var ErrPlayAlongSourceChanged = errors.New("play along source changed")

// PlayAlongSource is the account-admitted canonical stored source, not a
// track_sources alias, device URI, or user-supplied search signature.
type PlayAlongSource struct {
	TrackID                       int64
	StorageKey, SHA256            string
	Size                          int64
	DurationMS                    int
	SourceDurationMS              int
	Title, Artist, Album, Version string
	RecordingID, SourceType       string
	Verified, Private, UserEdited bool
	privateOwner                  uuid.UUID // populated only after repository admission
	sourceURL, lyricEvidence      string
}

func (s PlayAlongSource) Revision() string {
	if s.Private && s.privateOwner == uuid.Nil {
		return ""
	}
	return StoredPlaybackRevision(s.TrackID, s.StorageKey, s.SHA256, s.Size, s.privateOwner)
}

// StoredPlaybackRevision links the playback descriptor and derived timelines
// without exposing a storage handle or treating mutable metadata as byte identity.
func StoredPlaybackRevision(trackID int64, key, digest string, size int64, privateOwner uuid.UUID) string {
	if size <= 0 || !validStoredSHA256(digest) {
		return ""
	}
	if privateOwner != uuid.Nil {
		if !isPrivateImportKeyFor(key, privateOwner) {
			return ""
		}
	} else if !storage.IsDownloadSourceKey(key) {
		// Previous download keys were writable on replay. A stored digest
		// (even with a matching size) cannot vouch for what they serve now.
		return ""
	}
	// Quote variable-length coordinates before hashing, avoiding ambiguous
	// concatenations and keeping internal storage identifiers off the wire.
	identity := fmt.Sprintf("play-along/v1/%d/%q/%q/%d", trackID, key, digest, size)
	return fmt.Sprintf("%x", sha256.Sum256([]byte(identity)))
}

// Use the probed byte-bound extent when available, including for a final
// start-only lyric cue. Provider and catalog durations are only fallbacks.
func (s PlayAlongSource) TimelineDurationMS() int {
	if evidence, ok := s.storedLyricSource(); ok {
		return evidence.DurationMS
	}
	if s.SourceDurationMS > 0 {
		return s.SourceDurationMS
	}
	return s.DurationMS
}

func (s PlayAlongSource) ChordEligible() bool {
	return s.TimelineDurationMS() > 0 && s.Revision() != ""
}

func validStoredSHA256(digest string) bool {
	if len(digest) != 71 || !strings.HasPrefix(digest, "sha256:") || digest != strings.ToLower(digest) {
		return false
	}
	_, err := hex.DecodeString(digest[7:])
	return err == nil
}

// SourceNativeLyrics is observed by the durable extractor, not supplied by a
// download job or copied from the catalog/matcher's renamed fields. Duration
// is the probed audio stream extent of the object that was actually stored.
type SourceNativeLyrics struct {
	Title      string `json:"title"`
	Artist     string `json:"artist"`
	Album      string `json:"album,omitempty"`
	Version    string `json:"version,omitempty"`
	DurationMS int    `json:"duration_ms"`
}

func (e SourceNativeLyrics) valid() bool {
	if e.DurationMS < 1000 || e.DurationMS > 3_600_000 || strings.TrimSpace(e.Title) == "" || strings.TrimSpace(e.Artist) == "" {
		return false
	}
	for _, field := range [...]string{e.Title, e.Artist, e.Album, e.Version} {
		if len(field) > 512 || !utf8.ValidString(field) || strings.ContainsFunc(field, unicode.IsControl) {
			return false
		}
	}
	return true
}

type storedLyricEvidence struct {
	SourceNativeLyrics
	Provider  string `json:"provider"`
	Public    bool   `json:"public"`
	SourceURL string `json:"source_url"`
	Key       string `json:"storage_key"`
	SHA256    string `json:"sha256"`
	Size      int64  `json:"size"`
}

// WithPublicYouTubeLyricSource is for the durable ingestion producer only,
// after successful upload and its affirmative yt-dlp visibility/identity check.
// Apply after WithSource and WithDownloadStorage. Both facts are inserted
// with the new track, never attached to a deduplicated legacy row.
func WithPublicYouTubeLyricSource(e SourceNativeLyrics) TrackOption {
	return func(track *Track) {
		digest := track.StoredSourceSHA256
		if !e.valid() || track.SourceType.String != "youtube" || track.SourceURL.String == "" || len(track.SourceURL.String) > 2048 ||
			!storage.IsDownloadSourceKey(track.StorageKey.String) || track.FileSizeBytes.Int64 <= 0 || !validStoredSHA256(digest) {
			return
		}
		track.playAlongLyricSource, _ = json.Marshal(storedLyricEvidence{
			SourceNativeLyrics: e, Provider: "youtube", Public: true, SourceURL: track.SourceURL.String,
			Key: track.StorageKey.String, SHA256: digest, Size: track.FileSizeBytes.Int64,
		})
	}
}

func (s PlayAlongSource) storedLyricSource() (storedLyricEvidence, bool) {
	var e storedLyricEvidence
	ok := s.lyricEvidence != "" && json.Unmarshal([]byte(s.lyricEvidence), &e) == nil &&
		e.Key == s.StorageKey && e.SHA256 == s.SHA256 && e.Size == s.Size && e.SourceNativeLyrics.valid()
	return e, ok
}

func (s PlayAlongSource) NativeLyricSource() (SourceNativeLyrics, bool) {
	if s.Private || s.UserEdited || s.SourceType != "youtube" || s.sourceURL == "" || s.Revision() == "" {
		return SourceNativeLyrics{}, false
	}
	e, ok := s.storedLyricSource()
	if !ok || !e.Public || e.Provider != s.SourceType || e.SourceURL != s.sourceURL {
		return SourceNativeLyrics{}, false
	}
	return e.SourceNativeLyrics, true
}

func (s PlayAlongSource) PublicLyricLookupEligible() bool {
	_, ok := s.NativeLyricSource()
	return ok
}

// LyricRevision is a cue-cache identity, not a playback or chord revision.
// Include mutable metadata and the admission flag so the client can drop cues
// when a provider lane becomes ineligible or is disabled without changing bytes.
func (s PlayAlongSource) LyricRevision(enabled bool) string {
	identity := fmt.Sprintf("play-along-lyrics/v1/%q/%q/%q/%q/%q/%q/%q/%q/%q/%d/%d/%t/%t/%t/%t/%t",
		s.Revision(), s.Title, s.Artist, s.Album, s.Version, s.RecordingID, s.SourceType, s.sourceURL, s.lyricEvidence,
		s.DurationMS, s.SourceDurationMS, s.Verified, s.Private, s.UserEdited, enabled, s.PublicLyricLookupEligible())
	return fmt.Sprintf("%x", sha256.Sum256([]byte(identity)))
}

type PlayAlongChordState string

const (
	PlayAlongChordNotRequested PlayAlongChordState = "not_requested"
	PlayAlongChordPending      PlayAlongChordState = "pending"
	PlayAlongChordReady        PlayAlongChordState = "ready"
	PlayAlongChordFailed       PlayAlongChordState = "failed"
)

type PlayAlongChord struct {
	State PlayAlongChordState
	Chart json.RawMessage
}

type PlayAlongRepository struct {
	db              *DB
	analyzerVersion string
}

func NewPlayAlongRepository(db *DB, analyzerVersion string) *PlayAlongRepository {
	return &PlayAlongRepository{db: db, analyzerVersion: analyzerVersion}
}

const playAlongSourceColumns = `t.id, COALESCE(t.storage_key, ''), t.source_file_hash,
	COALESCE(t.file_size_bytes, 0), COALESCE(t.duration_ms, 0), t.title, COALESCE(t.artist, ''),
	COALESCE(t.album, ''), COALESCE(t.version, ''), COALESCE(t.mb_recording_id::text, ''),
	COALESCE(t.source_type, ''), t.mb_verified, t.private_owner_id IS NOT NULL,
	t.metadata_user_edited,
	CASE WHEN t.private_owner_id IS NOT NULL THEN COALESCE(t.duration_ms, 0)
		WHEN t.metadata_provenance #>> '{raw_provider,source_url}' = t.source_url
		AND t.metadata_provenance #>> '{raw_provider,duration_ms}' ~ '^[1-9][0-9]{0,7}$'
		THEN (t.metadata_provenance #>> '{raw_provider,duration_ms}')::integer ELSE 0 END,
	COALESCE(t.source_url, ''), COALESCE(t.play_along_lyric_source::text, '')`

const playAlongMembership = `WHERE ul.user_id = $1 AND ul.track_id = $2
	AND (t.private_owner_id IS NULL OR t.private_owner_id = $1)`

func (s *PlayAlongSource) scanFields() []any {
	return []any{&s.TrackID, &s.StorageKey, &s.SHA256, &s.Size, &s.DurationMS, &s.Title, &s.Artist, &s.Album,
		&s.Version, &s.RecordingID, &s.SourceType, &s.Verified, &s.Private, &s.UserEdited, &s.SourceDurationMS, &s.sourceURL, &s.lyricEvidence}
}

// Get uses one database snapshot for membership, canonical source, and chart.
// A ready chart for replaced source bytes is not a current result.
func (r *PlayAlongRepository) Get(ctx context.Context, userID uuid.UUID, trackID int64) (PlayAlongSource, PlayAlongChord, error) {
	var source PlayAlongSource
	var state PlayAlongChordState
	var revision string
	var result []byte
	err := r.db.QueryRowContext(ctx, `SELECT `+playAlongSourceColumns+`,
		COALESCE(c.source_revision, ''),
		COALESCE(CASE WHEN c.state = 'pending' AND c.lease_until <= statement_timestamp() THEN 'failed' ELSE c.state END, 'not_requested'),
		c.chart
		FROM user_library ul JOIN tracks t ON t.id = ul.track_id
		LEFT JOIN track_play_along_chords c ON c.track_id = t.id AND c.analyzer_version = $3 `+playAlongMembership,
		userID, trackID, r.analyzerVersion).
		Scan(append(source.scanFields(), &revision, &state, &result)...)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return PlayAlongSource{}, PlayAlongChord{}, ErrTrackNotFound
		}
		return PlayAlongSource{}, PlayAlongChord{}, fmt.Errorf("read play along: %w", err)
	}
	if source.Private {
		source.privateOwner = userID // membership query proved owner equality
	}
	if revision == "" || revision != source.Revision() {
		return source, PlayAlongChord{State: PlayAlongChordNotRequested}, nil
	}
	return source, PlayAlongChord{State: state, Chart: result}, nil
}

func lockPlayAlongSource(ctx context.Context, tx *sql.Tx, userID uuid.UUID, source PlayAlongSource) error {
	want := source.Revision()
	if want == "" {
		return ErrPlayAlongSourceChanged
	}
	// Membership deletion and committed track mutations serialize with our claim
	// or publication. The expensive external work never runs with these locks.
	var trackID int64
	if err := tx.QueryRowContext(ctx, `SELECT track_id FROM user_library
		WHERE user_id = $1 AND track_id = $2 FOR KEY SHARE`, userID, source.TrackID).Scan(&trackID); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return ErrTrackNotFound
		}
		return err
	}
	var current PlayAlongSource
	err := tx.QueryRowContext(ctx, `SELECT `+playAlongSourceColumns+` FROM tracks t
		WHERE t.id = $2 AND (t.private_owner_id IS NULL OR t.private_owner_id = $1) FOR SHARE`, userID, trackID).
		Scan(current.scanFields()...)
	if errors.Is(err, sql.ErrNoRows) {
		return ErrTrackNotFound
	}
	if err != nil {
		return err
	}
	if current.Private {
		current.privateOwner = userID
	}
	if current.Revision() != want || current.Private != source.Private || current.TimelineDurationMS() != source.TimelineDurationMS() {
		return ErrPlayAlongSourceChanged
	}
	return nil
}

// Claim is deduplicated across API processes. The fixed lease is longer than
// the job deadline; expired/failed attempts can be retried explicitly.
func (r *PlayAlongRepository) Claim(ctx context.Context, userID uuid.UUID, source PlayAlongSource) (uuid.UUID, error) {
	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return uuid.Nil, err
	}
	defer tx.Rollback()
	if err := lockPlayAlongSource(ctx, tx, userID, source); err != nil {
		return uuid.Nil, err
	}
	token := uuid.New()
	res, err := tx.ExecContext(ctx, `INSERT INTO track_play_along_chords AS c
		(track_id, source_revision, analyzer_version, claim, state, lease_until)
	VALUES ($1, $2, $3, $4, 'pending', statement_timestamp() + interval '3 minutes')
		ON CONFLICT (track_id, analyzer_version) DO UPDATE SET source_revision = excluded.source_revision,
		claim = excluded.claim,
		state = excluded.state, lease_until = excluded.lease_until, chart = NULL
		WHERE c.source_revision IS DISTINCT FROM excluded.source_revision
		   OR (c.state <> 'ready' AND c.lease_until <= statement_timestamp())`,
		source.TrackID, source.Revision(), r.analyzerVersion, token)
	if err != nil {
		return uuid.Nil, err
	}
	n, err := res.RowsAffected()
	if err != nil || n != 1 {
		return uuid.Nil, err
	}
	if err := tx.Commit(); err != nil {
		return uuid.Nil, err
	}
	return token, nil
}

// Finish checks the exact source and membership again after the worker I/O,
// then publishes only for the still-pending, unexpired claim. No failed or
// obsolete result can overwrite a later successful artifact.
func (r *PlayAlongRepository) Finish(ctx context.Context, userID uuid.UUID, source PlayAlongSource, token uuid.UUID, chart json.RawMessage) error {
	if len(chart) == 0 || len(chart) > PlayAlongChartMaxBytes || !json.Valid(chart) {
		return errors.New("invalid play along chart")
	}
	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := lockPlayAlongSource(ctx, tx, userID, source); err != nil {
		return err
	}
	res, err := tx.ExecContext(ctx, `UPDATE track_play_along_chords SET state = 'ready', chart = $4::jsonb
		WHERE track_id = $1 AND source_revision = $2 AND claim = $3 AND state = 'pending'
		AND lease_until > statement_timestamp() AND analyzer_version = $5`, source.TrackID, source.Revision(), token, string(chart), r.analyzerVersion)
	if err != nil {
		return err
	}
	n, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if n != 1 {
		return ErrPlayAlongSourceChanged
	}
	return tx.Commit()
}

// Fail retires only this claim, without attaching any result or exposing the
// reason. A short cooldown prevents immediate retry loops after a fault.
func (r *PlayAlongRepository) Fail(ctx context.Context, source PlayAlongSource, token uuid.UUID) error {
	_, err := r.db.ExecContext(ctx, `UPDATE track_play_along_chords
		SET state = 'failed', lease_until = statement_timestamp() + interval '15 seconds'
		WHERE track_id = $1 AND source_revision = $2 AND claim = $3 AND state = 'pending' AND analyzer_version = $4`,
		source.TrackID, source.Revision(), token, r.analyzerVersion)
	return err
}
