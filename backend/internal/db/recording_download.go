package db

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"

	"github.com/google/uuid"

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
		return nil, err
	}
	return &recording, nil
}

// FindRecordingDownload returns the job an identical earlier request created, or
// nil. A failed job does not count, nor does a finished one whose song has since
// left the Library: both must be able to start again.
func (s *SourceSelectionIngestion) FindRecordingDownload(ctx context.Context, userID uuid.UUID, recordingMBID, request string) (*SourceSelectionDownload, error) {
	return findRecordingDownload(ctx, s.db, userID, recordingMBID, request)
}

func findRecordingDownload(ctx context.Context, q trackQueryRower, userID uuid.UUID, recordingMBID, request string) (*SourceSelectionDownload, error) {
	var id, decision uuid.UUID
	var track sql.NullInt64
	var status string
	var snapshot, recording []byte
	err := q.QueryRowContext(ctx, `
		SELECT j.id, d.id, j.status, j.track_id, d.selected_candidate, j.recording
		FROM download_jobs j
		JOIN source_selection_decisions d ON d.download_job_id = j.id AND d.user_id = j.user_id
		WHERE j.user_id = $1 AND j.recording->>'mbid' = $2 AND j.recording->>'request' = $3
		  AND j.status <> 'failed'
		  AND (j.status <> 'complete' OR EXISTS (
			SELECT 1 FROM user_library l
			JOIN track_metadata_overrides o ON o.user_id = l.user_id AND o.track_id = l.track_id
			WHERE l.user_id = j.user_id AND l.track_id = j.track_id AND o.recording->>'mbid' = $2))
		ORDER BY j.created_at DESC, j.id LIMIT 1`, userID, recordingMBID, request).
		Scan(&id, &decision, &status, &track, &snapshot, &recording)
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
		return nil, fmt.Errorf("decode recording download: %w", err)
	}
	job := newSourceSelectionDownloadJob(userID, candidate)
	job.ID, job.Status = id.String(), status
	if track.Valid {
		job.TrackID = &track.Int64
	}
	return &SourceSelectionDownload{
		Decision: &SourceSelectionDecision{ID: decision, UserID: userID}, Job: job, Candidate: candidate, Existing: true,
	}, nil
}

// CreateRecordingDownload commits one source for a catalog song with its
// decision and job. Concurrent identical requests share the first one's job.
func (s *SourceSelectionIngestion) CreateRecordingDownload(ctx context.Context, userID uuid.UUID, candidate download.SourceCandidate, reason string) (*SourceSelectionDownload, error) {
	if s == nil || s.db == nil || candidate.Recording == nil || candidate.Recording.MBID == "" || candidate.Recording.Request == "" {
		return nil, fmt.Errorf("%w: recording download", ErrInvalidSourceSelection)
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	recording := candidate.Recording
	if _, err := tx.ExecContext(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, "recording-add:"+userID.String()+":"+recording.MBID); err != nil {
		return nil, fmt.Errorf("lock recording download: %w", err)
	}
	if prior, err := findRecordingDownload(ctx, tx, userID, recording.MBID, recording.Request); err != nil || prior != nil {
		return prior, err
	}
	decision, err := createTrustedDecision(ctx, tx, userID, SourceSelectionOriginDirectURL, trustedCandidate(candidate, SourceSelectionOriginDirectURL), reason)
	if err != nil {
		return nil, err
	}
	persisted, err := createDownloadForDecision(ctx, tx, userID, decision, candidate)
	if err != nil {
		return nil, err
	}
	if err := tx.Commit(); err != nil {
		return nil, err
	}
	return persisted, nil
}
