package db

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/radio"
)

// Use the same exact-copy policy as catalog search and signing. A Library
// association also rules out returning an unverified copy as an unsaved song.
const radioRecording = ` FROM catalog_entries e ` + catalogAvailability + `
 JOIN catalog_grants exact ON exact.source_id=playable.source_id `

const radioUnowned = `e.kind='song' AND mine.id IS NULL AND (e.released_on IS NULL OR e.released_on<=CURRENT_DATE)
 AND NOT EXISTS (SELECT 1 FROM user_library l JOIN tracks t ON t.id=l.track_id WHERE l.user_id=$1 AND t.mb_recording_id=e.mbid)`

func (r *LibraryRepository) radioRecordings(ctx context.Context, tx *sql.Tx, user uuid.UUID, w radioWindow, seeds []radio.Seed) ([]radio.Candidate, error) {
	c := w.request.Context()
	h := w.hints()
	// A verified candidate may use only unverified context credits.
	for _, seed := range seeds {
		h.addContextArtist(seed.Features)
	}
	artists := append(h.artistIDs, h.neighbors...)
	// Start from grants rather than scanning the public metadata catalog.
	// CASE treats absent arrays as nonmatches. Rank evidence before variation
	// and popularity, including credits without a published representative.
	rows, err := tx.QueryContext(ctx, `WITH pool AS MATERIALIZED (
        SELECT DISTINCT recording_id FROM catalog_grants WHERE ready_at IS NOT NULL AND revoked_at IS NULL AND expires_at>now()
    ) SELECT e.record,playable.source_id,playable.can_save,exact.storage_key,exact.file_size_bytes,
        e.xmin::text,exact.xmin::text, COALESCE(a.bpm,0),COALESCE(a.camelot,''),
        COALESCE(e.released_on BETWEEN CURRENT_DATE-90 AND CURRENT_DATE,false)`+radioRecording+`
    JOIN pool ON pool.recording_id=e.mbid
    CROSS JOIN LATERAL (SELECT `+radioTasteKey("e.record->>'artist'", "$15, $16")+` AS credit) k
    LEFT JOIN mb_acousticbrainz a ON a.recording_mbid=e.mbid
    WHERE `+radioUnowned+`
        AND e.mbid <> ALL($2::uuid[]) AND NOT (e.artist_ids && $3::uuid[])
        AND NOT EXISTS (SELECT 1 FROM playlist_tracks p JOIN tracks t ON t.id=p.track_id WHERE p.playlist_id=$4 AND t.mb_recording_id=e.mbid)
    ORDER BY CASE
        WHEN e.mbid=ANY($5::uuid[]) THEN 0
        WHEN e.artist_ids && $6::uuid[] OR e.album_ids && $7::uuid[] OR k.credit=ANY($8::text[]) THEN 1
        WHEN cardinality(e.artist_ids)=0 AND k.credit=ANY($17::text[]) THEN 1
        WHEN e.mbid=ANY($9::uuid[]) OR e.artist_ids && $9::uuid[] OR e.album_ids && $9::uuid[]
            OR k.credit=ANY($10::text[]) THEN 2
        WHEN e.mbid=ANY($11::uuid[]) OR e.artist_ids && $11::uuid[] OR e.album_ids && $11::uuid[]
            OR k.credit=ANY($12::text[]) THEN 3
        ELSE 4 END,
        CASE WHEN $13::bigint>0 THEN hashtextextended(e.mbid::text,$13) END, e.weight DESC,e.mbid LIMIT $14`,
		user, pq.Array(w.excluded), pq.Array(w.blocked), c.PlaylistID, pq.Array(h.direct), pq.Array(artists), pq.Array(h.albums),
		pq.Array(h.unverified), pq.Array(h.libraryIDs), pq.Array(h.library), pq.Array(h.importIDs), pq.Array(h.imports), c.Variation, radio.CandidateLimit, radioCaseFrom, radioCaseTo, pq.Array(h.credits))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var rowsOut []radio.Candidate
	for rows.Next() {
		var row radio.Candidate
		var entry catalog.Entry
		var rec catalog.Record
		var data []byte
		if err := rows.Scan(&data, &entry.SourceID, &entry.CanSave, &row.StorageKey, &row.StreamSize, &row.MembershipRevision, &row.SourceRevision,
			&row.Features.BPM, &row.Features.Camelot, &row.Features.RecentRelease); err != nil {
			return nil, err
		}
		if err := json.Unmarshal(data, &rec); err != nil {
			return nil, err
		}
		entry.Identity = rec.Identity
		row.Recording = &entry
		row.Artist, row.Title, row.Album, row.DurationMs = rec.Artist, rec.Title, rec.Album, rec.DurationMS
		r.applyRecording(&row.Features, rec)
		w.personalize(&row, rec)
		rowsOut = append(rowsOut, row)
	}
	return rowsOut, rows.Err()
}

// CurrentRadioRecordings rechecks both the publication row and the exact
// source after object I/O. Never substitute a different copy here.
func (r *LibraryRepository) CurrentRadioRecordings(ctx context.Context, user uuid.UUID, checked []radio.Match) (map[string]bool, error) {
	if len(checked) > radio.ProbeLimit || user == uuid.Nil {
		return nil, radio.ErrInvalidRequest
	}
	current := make(map[string]bool, len(checked))
	if len(checked) == 0 {
		return current, nil
	}
	ctx, cancel := context.WithTimeout(ctx, radioReadTimeout)
	defer cancel()
	var mbids, sources, records, grants []string
	for _, m := range checked {
		c := m.Candidate
		if c.Recording == nil {
			return nil, radio.ErrInvalidRequest
		}
		mbids = append(mbids, c.Recording.MBID)
		sources = append(sources, c.Recording.SourceID)
		records = append(records, c.MembershipRevision)
		grants = append(grants, c.SourceRevision)
	}
	rows, err := r.db.QueryContext(ctx, `SELECT exact.source_id`+radioRecording+`
        JOIN unnest($2::uuid[],$3::uuid[],$4::text[],$5::text[]) checked(mbid,source_id,record_rev,grant_rev)
        ON checked.mbid=e.mbid AND checked.source_id=exact.source_id AND checked.record_rev=e.xmin::text AND checked.grant_rev=exact.xmin::text
        WHERE `+radioUnowned+` AND EXISTS(SELECT 1 FROM catalog_publication WHERE id=1)`,
		user, pq.Array(mbids), pq.Array(sources), pq.Array(records), pq.Array(grants))
	if err != nil {
		return nil, fmt.Errorf("recheck radio source: %w", err)
	}
	defer rows.Close()
	for rows.Next() {
		var source string
		if err := rows.Scan(&source); err != nil {
			return nil, fmt.Errorf("read radio source: %w", err)
		}
		current[source] = true
	}
	return current, rows.Err()
}
