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

// lockRecordings makes one account's adds and arrivals of catalog songs take
// turns until tx ends.
func lockRecordings(ctx context.Context, tx *sql.Tx, userID uuid.UUID) error {
	if _, err := tx.ExecContext(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, "recording-add:"+userID.String()); err != nil {
		return fmt.Errorf("lock the account's recordings: %w", err)
	}
	return nil
}

// checkUploadUnused returns download.UploadUsedError if the account's Library has
// an upload as a song other than mbid. The upload is trackID, or any track that
// came from sourceURL.
func checkUploadUnused(ctx context.Context, tx *sql.Tx, userID uuid.UUID, mbid string, trackID int64, sourceURL string) error {
	var used download.UploadUsedError
	err := tx.QueryRowContext(ctx, `
		SELECT song.mbid, COALESCE(o.title, t.title)
		FROM user_library l
		JOIN tracks t ON t.id = l.track_id AND t.private_owner_id IS NULL
		LEFT JOIN track_metadata_overrides o ON o.user_id = l.user_id AND o.track_id = l.track_id
		CROSS JOIN LATERAL (SELECT COALESCE(o.recording->>'mbid', CASE WHEN t.mb_verified THEN t.mb_recording_id::text END) AS mbid) song
		WHERE l.user_id = $1 AND song.mbid <> $2
		  AND (t.id = $3 OR $4 <> '' AND (t.source_url = $4 OR
			t.id IN (SELECT track_id FROM download_jobs WHERE user_id = $1 AND url = $4 AND track_id IS NOT NULL)))
		ORDER BY t.id LIMIT 1`, userID, mbid, trackID, sourceURL).Scan(&used.RecordingMBID, &used.Title)
	if errors.Is(err, sql.ErrNoRows) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("check what an upload is saved as: %w", err)
	}
	return &used
}

// SaveRecording puts a finished download in one account's Library as the song it
// was asked for. The shared track is untouched. It refuses if a newer choice
// replaced the job, or if the Library has the upload as another song by now. An
// upload the listener chose takes the place of the copy they had.
func (r *LibraryRepository) SaveRecording(ctx context.Context, userID uuid.UUID, jobID string, trackID int64, recording download.Recording) error {
	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := lockRecordings(ctx, tx, userID); err != nil {
		return err
	}
	if id, err := uuid.Parse(jobID); err == nil {
		var replaced bool
		err := tx.QueryRowContext(ctx, `SELECT status = 'failed' FROM download_jobs WHERE id = $1 AND user_id = $2`, id, userID).Scan(&replaced)
		if err != nil && !errors.Is(err, sql.ErrNoRows) {
			return fmt.Errorf("read recording download: %w", err)
		}
		if replaced {
			return download.ErrReplaced
		}
	}
	if err := checkUploadUnused(ctx, tx, userID, recording.MBID, trackID, ""); err != nil {
		return err
	}
	if recording.Chosen == download.ChosenListener {
		if err := replaceCopies(ctx, tx, userID, recording.MBID, trackID); err != nil {
			return err
		}
	}
	if err := setTrackRecording(ctx, tx, userID, trackID, recording); err != nil {
		return err
	}
	if _, err := addTrackToLibrary(ctx, tx, userID, trackID); err != nil && !errors.Is(err, ErrTrackAlreadyInLibrary) {
		return err
	}
	return tx.Commit()
}

// replaceCopies puts a track where the account has other copies of a song: in the
// Library since the same day, with its like and the names they typed, and in their
// playlists. One from elsewhere takes the pick too, and its next sync keeps it. A
// copy that a saved mix uses stays in the Library, because a mix is cut to one
// file's exact sound.
func replaceCopies(ctx context.Context, tx *sql.Tx, userID uuid.UUID, mbid string, trackID int64) error {
	var copies []int64
	if err := tx.QueryRowContext(ctx, `
		SELECT array_agg(t.id ORDER BY o.recording IS NULL, t.id)
		FROM user_library l
		JOIN tracks t ON t.id = l.track_id AND t.private_owner_id IS NULL
		LEFT JOIN track_metadata_overrides o ON o.user_id = l.user_id AND o.track_id = l.track_id
		WHERE l.user_id = $1 AND t.id <> $3
		  AND COALESCE(o.recording->>'mbid', CASE WHEN t.mb_verified THEN t.mb_recording_id::text END) = $2
		  -- Once there is a pick, a verified copy next to it is its own track.
		  AND (o.recording IS NOT NULL OR NOT EXISTS (SELECT 1 FROM user_library pl
			JOIN track_metadata_overrides po ON po.user_id = pl.user_id AND po.track_id = pl.track_id
			WHERE pl.user_id = $1 AND po.recording->>'mbid' = $2))`, userID, mbid, trackID).Scan(pq.Array(&copies)); err != nil {
		return fmt.Errorf("find copies to replace: %w", err)
	}
	for _, old := range copies {
		if err := replaceCopy(ctx, tx, userID, old, trackID); err != nil {
			return fmt.Errorf("replace track %d by %d: %w", old, trackID, err)
		}
	}
	return nil
}

func replaceCopy(ctx context.Context, tx *sql.Tx, userID uuid.UUID, old, trackID int64) error {
	// A name typed on the new copy wins over the same one from the old copy. Names
	// left on a track that is not in the Library are older than both.
	typed := func(field string) string {
		return fmt.Sprintf(`%[1]s = CASE WHEN o.recording IS NULL AND EXISTS (SELECT 1 FROM user_library WHERE user_id = $1 AND track_id = $3)
			THEN COALESCE(o.%[1]s, EXCLUDED.%[1]s) ELSE EXCLUDED.%[1]s END`, field)
	}
	for _, statement := range []string{
		`WITH old AS (DELETE FROM track_metadata_overrides WHERE user_id = $1 AND track_id = $2 RETURNING title, artist, album, recording)
			INSERT INTO track_metadata_overrides AS o (user_id, track_id, title, artist, album, recording)
			SELECT $1, $3, title, artist, album, recording FROM old
			ON CONFLICT (user_id, track_id) DO UPDATE SET ` + typed("title") + `, ` + typed("artist") + `, ` + typed("album") + `, recording = EXCLUDED.recording`,
		`WITH old AS (DELETE FROM track_favorites WHERE user_id = $1 AND track_id = $2 RETURNING created_at)
			INSERT INTO track_favorites (user_id, track_id, created_at) SELECT $1, $3, created_at FROM old
			ON CONFLICT (user_id, track_id) DO NOTHING`,
	} {
		if _, err := tx.ExecContext(ctx, statement, userID, old, trackID); err != nil {
			return err
		}
	}

	// Other playlist writers lock the playlist first, then import items, then entries.
	var playlists []int64
	if err := tx.QueryRowContext(ctx, `
		SELECT array_agg(id) FROM (
			SELECT p.id FROM playlists p WHERE p.user_id = $1
			  AND (EXISTS (SELECT 1 FROM playlist_tracks t WHERE t.playlist_id = p.id AND t.track_id = $2)
			    OR EXISTS (SELECT 1 FROM playlist_source_bindings b JOIN playlist_source_entries e ON e.source_binding_id = b.id
					WHERE b.playlist_id = p.id AND e.track_id = $2))
			ORDER BY p.id FOR UPDATE) mine`, userID, old).Scan(pq.Array(&playlists)); err != nil {
		return fmt.Errorf("lock playlists: %w", err)
	}
	if len(playlists) > 0 {
		for _, statement := range []string{
			`UPDATE playlist_import_items i SET track_id = $3, updated_at = NOW()
				FROM playlist_import_jobs j WHERE j.id = i.import_job_id AND j.playlist_id = ANY($1) AND i.track_id = $2`,
			`UPDATE playlist_source_entries e SET track_id = $3, updated_at = NOW()
				FROM playlist_source_bindings b WHERE b.id = e.source_binding_id AND b.playlist_id = ANY($1) AND e.track_id = $2`,
			// A playlist has a track once. Where the new one is already in, the old one leaves.
			`WITH gone AS (
				DELETE FROM playlist_tracks t WHERE t.playlist_id = ANY($1) AND t.track_id = $2
				  AND EXISTS (SELECT 1 FROM playlist_tracks n WHERE n.playlist_id = t.playlist_id AND n.track_id = $3)
				RETURNING t.playlist_id, t.position
			) UPDATE playlist_tracks t SET position = t.position - 1 FROM gone WHERE t.playlist_id = gone.playlist_id AND t.position > gone.position`,
			`UPDATE playlist_tracks SET track_id = $3 WHERE playlist_id = ANY($1) AND track_id = $2`,
		} {
			if _, err := tx.ExecContext(ctx, statement, pq.Array(playlists), old, trackID); err != nil {
				return fmt.Errorf("update playlists: %w", err)
			}
		}
		if _, err := tx.ExecContext(ctx, `UPDATE playlists SET updated_at = NOW() WHERE id = ANY($1)`, pq.Array(playlists)); err != nil {
			return err
		}
	}

	if _, err := tx.ExecContext(ctx, `
		INSERT INTO user_library (user_id, track_id, added_at) SELECT user_id, $3, added_at FROM user_library WHERE user_id = $1 AND track_id = $2
		ON CONFLICT (user_id, track_id) DO NOTHING`, userID, old, trackID); err != nil {
		return err
	}
	_, err := tx.ExecContext(ctx, `
		DELETE FROM user_library WHERE user_id = $1 AND track_id = $2 AND NOT EXISTS (SELECT 1 FROM mix_plans m
			WHERE m.user_id = $1 AND m.payload @> jsonb_build_object('clips', jsonb_build_array(jsonb_build_object('trackId', $2::bigint))))`, userID, old)
	return err
}

// setTrackRecording keeps what the listener typed themselves, unless they typed
// it for another song.
func setTrackRecording(ctx context.Context, tx *sql.Tx, userID uuid.UUID, trackID int64, recording download.Recording) error {
	data, err := recordingJSON(&recording)
	if err != nil {
		return err
	}
	kept := func(field string) string {
		return fmt.Sprintf(`CASE WHEN o.%[1]s IS NOT NULL AND (o.recording IS NULL OR
			o.recording->>'mbid' = EXCLUDED.recording->>'mbid' AND o.%[1]s IS DISTINCT FROM o.recording->>'%[1]s')
			THEN o.%[1]s ELSE EXCLUDED.%[1]s END`, field)
	}
	result, err := tx.ExecContext(ctx, `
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

// RecordingDownload is where an account already stands with one request for a
// recording: a saved copy, a download in progress, or neither.
type RecordingDownload struct {
	TrackID  int64
	Download *SourceSelectionDownload
	// Replaced are older jobs for the song that this request ended.
	Replaced []string
}

func (d RecordingDownload) Found() bool { return d.TrackID != 0 || d.Download != nil }

// FindRecordingDownload reads that state. An empty sourceURL accepts a copy or a
// download from any source; otherwise only the same source is the same request.
func (s *SourceSelectionIngestion) FindRecordingDownload(ctx context.Context, userID uuid.UUID, mbid, sourceURL string) (RecordingDownload, error) {
	state, err := findRecordingDownload(ctx, s.db, userID, mbid, sourceURL)
	if err != nil || state.TrackID == 0 || sourceURL == "" {
		return state, err
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return RecordingDownload{}, err
	}
	defer tx.Rollback()
	if err := lockRecordings(ctx, tx, userID); err != nil {
		return RecordingDownload{}, err
	}
	if state, err = settleRecording(ctx, tx, userID, mbid, sourceURL); err != nil {
		return RecordingDownload{}, err
	}
	return state, tx.Commit()
}

// settleRecording reads the state under the account's lock. Choosing the copy
// that is already saved takes back a newer choice that is still on its way.
func settleRecording(ctx context.Context, tx *sql.Tx, userID uuid.UUID, mbid, sourceURL string) (RecordingDownload, error) {
	state, err := findRecordingDownload(ctx, tx, userID, mbid, sourceURL)
	if err == nil && state.TrackID != 0 && sourceURL != "" {
		state.Replaced, err = endRecordingDownloads(ctx, tx, userID, download.ErrReplaced.Error(), `recording->>'mbid' = $3 AND url <> $4`, mbid, sourceURL)
	}
	return state, err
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
	track := owned[mbid]
	if track != 0 && sourceURL != "" {
		var same bool
		if err := q.QueryRowContext(ctx, `SELECT EXISTS (SELECT 1 FROM tracks WHERE id = $2 AND source_url = $3)
			OR EXISTS (SELECT 1 FROM download_jobs WHERE user_id = $1 AND track_id = $2 AND url = $3)`, userID, track, sourceURL).Scan(&same); err != nil {
			return RecordingDownload{}, fmt.Errorf("compare a saved copy's source: %w", err)
		}
		if !same {
			track = 0
		}
	}
	if track != 0 {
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
// identical requests share one job. A listener's choice ends their unfinished
// downloads of the song from other uploads; an automatic one never does.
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
	if err := lockRecordings(ctx, tx, userID); err != nil {
		return RecordingDownload{}, err
	}
	sourceURL := candidate.SourceURL
	if recording.Chosen == download.ChosenAutomatic {
		sourceURL = ""
	}
	if state, err := settleRecording(ctx, tx, userID, recording.MBID, sourceURL); err != nil {
		return RecordingDownload{}, err
	} else if state.Found() {
		return state, tx.Commit()
	}
	if err := checkUploadUnused(ctx, tx, userID, recording.MBID, 0, candidate.SourceURL); err != nil {
		return RecordingDownload{}, err
	}
	var replaced []string
	if recording.Chosen == download.ChosenListener {
		if replaced, err = endRecordingDownloads(ctx, tx, userID, download.ErrReplaced.Error(), `recording->>'mbid' = $3`, recording.MBID); err != nil {
			return RecordingDownload{}, err
		}
	}
	decision, err := createTrustedDecision(ctx, tx, userID, SourceSelectionOriginDirectURL, trustedCandidate(candidate, SourceSelectionOriginDirectURL), reason)
	if err != nil {
		return RecordingDownload{}, err
	}
	created, err := createDownloadForDecision(ctx, tx, userID, decision, candidate)
	if err != nil {
		return RecordingDownload{}, err
	}
	return RecordingDownload{Download: created, Replaced: replaced}, tx.Commit()
}

// EndRecordingDownload settles a job the queue already calls failed. The worker
// writes the queue first, so the row can miss a failure and keep answering for
// the song.
func (s *SourceSelectionIngestion) EndRecordingDownload(ctx context.Context, userID uuid.UUID, jobID, reason string) error {
	_, err := endRecordingDownloads(ctx, s.db, userID, reason, `id = $3::uuid AND recording IS NOT NULL`, jobID)
	return err
}

func endRecordingDownloads(ctx context.Context, q queryer, userID uuid.UUID, reason, which string, values ...any) ([]string, error) {
	rows, err := q.QueryContext(ctx, `
		UPDATE download_jobs SET status = 'failed', error = $2, updated_at = clock_timestamp(), completed_at = clock_timestamp()
		WHERE user_id = $1 AND status NOT IN ('complete', 'failed') AND `+which+` RETURNING id`, append([]any{userID, reason}, values...)...)
	if err != nil {
		return nil, fmt.Errorf("end recording downloads: %w", err)
	}
	defer rows.Close()
	var ended []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, fmt.Errorf("end recording downloads: %w", err)
		}
		ended = append(ended, id)
	}
	return ended, rows.Err()
}
