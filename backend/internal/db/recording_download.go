package db

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/download"
)

func recordingJSON(recording *download.Recording) (any, error) {
	if recording == nil {
		return nil, nil
	}
	data, err := json.Marshal(recording)
	if err != nil {
		return nil, fmt.Errorf("marshal recording: %w", err)
	}
	return string(data), nil
}

func parseRecording(data []byte) (*download.Recording, error) {
	if len(data) == 0 {
		return nil, nil
	}
	var recording download.Recording
	if err := json.Unmarshal(data, &recording); err != nil {
		return nil, fmt.Errorf("decode recording: %w", err)
	}
	return &recording, nil
}

// Owned maps recordings to the copy this account can play from its Library: one
// it added as that song, else a verified copy. A pick counts only for the account
// that made it, and it outranks what the shared row was matched to.
func (r *CatalogRepository) Owned(ctx context.Context, user uuid.UUID, recordings []string) (map[string]int64, error) {
	return ownedRecordings(ctx, r.db, user, recordings)
}

type queryer interface {
	QueryContext(context.Context, string, ...any) (*sql.Rows, error)
}

func ownedRecordings(ctx context.Context, q queryer, user uuid.UUID, recordings []string) (map[string]int64, error) {
	owned := make(map[string]int64)
	if len(recordings) == 0 {
		return owned, nil
	}
	rows, err := q.QueryContext(ctx, `
		SELECT DISTINCT ON (mbid) mbid, id FROM (
			SELECT o.recording->>'mbid' AS mbid, t.id, 0 AS rank
			FROM track_metadata_overrides o
			JOIN user_library l ON l.user_id = o.user_id AND l.track_id = o.track_id
			JOIN tracks t ON t.id = o.track_id AND t.private_owner_id IS NULL
			WHERE o.user_id = $1 AND o.recording->>'mbid' = ANY($2::text[])
			UNION ALL
			SELECT e.mbid::text, mine.id, 1
			FROM (SELECT 'song' AS kind, unnest($2::text[])::uuid AS mbid) e
			JOIN LATERAL (SELECT t.id `+ownedCatalogTrack+`
				AND NOT EXISTS (SELECT 1 FROM track_metadata_overrides o
					WHERE o.user_id = $1 AND o.track_id = t.id AND o.recording->>'mbid' <> e.mbid::text)
				ORDER BY t.id LIMIT 1) mine ON TRUE
		) copies ORDER BY mbid, rank, id`, user, pq.Array(recordings))
	if err != nil {
		return nil, fmt.Errorf("find owned recordings: %w", err)
	}
	defer rows.Close()
	for rows.Next() {
		var mbid string
		var track int64
		if err := rows.Scan(&mbid, &track); err != nil {
			return nil, fmt.Errorf("find owned recordings: %w", err)
		}
		owned[mbid] = track
	}
	return owned, rows.Err()
}

// markOwned gives search results the same answer as Owned.
func markOwned(ctx context.Context, q queryer, user uuid.UUID, entries []catalog.Entry) error {
	var songs []string
	for _, entry := range entries {
		if entry.Kind == catalog.Song {
			songs = append(songs, entry.MBID)
		}
	}
	owned, err := ownedRecordings(ctx, q, user, songs)
	if err != nil {
		return err
	}
	for i := range entries {
		if entries[i].Kind != catalog.Song {
			continue
		}
		entries[i].TrackID = owned[entries[i].MBID]
		entries[i].CanSave = entries[i].CanSave && entries[i].TrackID == 0
	}
	return nil
}

// SetTrackRecording remembers, for one account, which catalog song it added a
// shared track as. The shared row is untouched. What the listener typed themselves
// stays, unless they typed it for another song.
func (r *LibraryRepository) SetTrackRecording(ctx context.Context, userID uuid.UUID, trackID int64, recording download.Recording) error {
	data, err := recordingJSON(&recording)
	if err != nil {
		return err
	}
	kept := func(field string) string {
		return fmt.Sprintf(`CASE WHEN o.%[1]s IS NOT NULL AND (o.recording IS NULL OR
			o.recording->>'mbid' = EXCLUDED.recording->>'mbid' AND o.%[1]s IS DISTINCT FROM o.recording->>'%[1]s')
			THEN o.%[1]s ELSE EXCLUDED.%[1]s END`, field)
	}
	result, err := r.db.ExecContext(ctx, `
		INSERT INTO track_metadata_overrides AS o (user_id, track_id, title, artist, album, recording)
		SELECT $1, id, $3, NULLIF($4, ''), NULLIF($5, ''), $6::jsonb FROM tracks WHERE id = $2 AND private_owner_id IS NULL
		ON CONFLICT (user_id, track_id) DO UPDATE SET title = `+kept("title")+`, artist = `+kept("artist")+`,
			album = `+kept("album")+`, recording = EXCLUDED.recording, updated_at = NOW()`,
		userID, trackID, recording.Title, recording.Artist, recording.Album, data)
	if err != nil {
		return fmt.Errorf("remember the song track %d was added as: %w", trackID, err)
	}
	if rows, err := result.RowsAffected(); err != nil || rows != 1 {
		return errors.Join(ErrTrackNotFound, err)
	}
	return nil
}

// RecordingDownload is where an account already stands with one recording: a
// playable copy, a download in progress, or neither.
type RecordingDownload struct {
	TrackID  int64
	Download *SourceSelectionDownload
}

// FindRecordingDownload reads that state. An empty sourceURL accepts a download
// from any source; otherwise only the same source is the same request.
func (s *SourceSelectionIngestion) FindRecordingDownload(ctx context.Context, userID uuid.UUID, mbid, sourceURL string) (RecordingDownload, error) {
	return findRecordingDownload(ctx, s.db, userID, mbid, sourceURL)
}

func findRecordingDownload(ctx context.Context, q interface {
	queryer
	trackQueryRower
}, userID uuid.UUID, mbid, sourceURL string) (RecordingDownload, error) {
	// A job reaches the Library before it stops being active. Read it first, so
	// one finishing now is seen by at least one of the two reads.
	active, err := activeRecordingDownload(ctx, q, userID, mbid, sourceURL)
	if err != nil {
		return RecordingDownload{}, err
	}
	owned, err := ownedRecordings(ctx, q, userID, []string{mbid})
	if err != nil {
		return RecordingDownload{}, err
	}
	if track := owned[mbid]; track != 0 {
		return RecordingDownload{TrackID: track}, nil
	}
	return RecordingDownload{Download: active}, nil
}

func activeRecordingDownload(ctx context.Context, q trackQueryRower, userID uuid.UUID, mbid, sourceURL string) (*SourceSelectionDownload, error) {
	var id, decision uuid.UUID
	var status string
	var snapshot, recording []byte
	err := q.QueryRowContext(ctx, `
		SELECT j.id, d.id, j.status, d.selected_candidate, j.recording
		FROM download_jobs j
		JOIN source_selection_decisions d ON d.download_job_id = j.id AND d.user_id = j.user_id
		WHERE j.user_id = $1 AND j.recording->>'mbid' = $2 AND ($3 = '' OR j.url = $3)
		  AND j.status NOT IN ('failed', 'complete')
		ORDER BY j.created_at DESC, j.id LIMIT 1`, userID, mbid, sourceURL).
		Scan(&id, &decision, &status, &snapshot, &recording)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("find recording download: %w", err)
	}
	candidate, err := candidateFromPersistedSelection(snapshot)
	if err != nil {
		return nil, fmt.Errorf("decode recording download: %w", err)
	}
	if candidate.Recording, err = parseRecording(recording); err != nil {
		return nil, err
	}
	job := newSourceSelectionDownloadJob(userID, candidate)
	job.ID, job.Status = id.String(), status
	return &SourceSelectionDownload{
		Decision: &SourceSelectionDecision{ID: decision, UserID: userID}, Job: job, Candidate: candidate,
	}, nil
}

// CreateRecordingDownload commits one source for a catalog song with its decision
// and job. It checks the account's state again under a lock, so concurrent
// identical requests share one job.
func (s *SourceSelectionIngestion) CreateRecordingDownload(ctx context.Context, userID uuid.UUID, candidate download.SourceCandidate, reason string) (RecordingDownload, error) {
	recording := candidate.Recording
	if recording == nil || recording.MBID == "" || recording.Title == "" {
		return RecordingDownload{}, fmt.Errorf("%w: recording download", ErrInvalidSourceSelection)
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return RecordingDownload{}, err
	}
	defer tx.Rollback()
	if _, err := tx.ExecContext(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, "recording-add:"+userID.String()+":"+recording.MBID); err != nil {
		return RecordingDownload{}, fmt.Errorf("lock recording download: %w", err)
	}
	sourceURL := candidate.SourceURL
	if recording.Chosen == download.ChosenAutomatic {
		sourceURL = ""
	}
	if state, err := findRecordingDownload(ctx, tx, userID, recording.MBID, sourceURL); err != nil || state != (RecordingDownload{}) {
		return state, err
	}
	decision, err := createTrustedDecision(ctx, tx, userID, SourceSelectionOriginDirectURL, trustedCandidate(candidate, SourceSelectionOriginDirectURL), reason)
	if err != nil {
		return RecordingDownload{}, err
	}
	created, err := createDownloadForDecision(ctx, tx, userID, decision, candidate)
	if err != nil {
		return RecordingDownload{}, err
	}
	return RecordingDownload{Download: created}, tx.Commit()
}
