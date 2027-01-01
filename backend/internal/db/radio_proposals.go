package db

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"slices"
	"strings"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/radio"
)

func (r LibraryRepository) WithRadioPool(pool *RadioPool) *LibraryRepository {
	r.radioPool = pool
	return &r
}

// A continuation can be seeded by a discovery this listener was offered. A
// supplied MBID by itself cannot direct a provider lookup or a cache write.
func (w *radioWindow) offeredSeed(ctx context.Context, tx *sql.Tx, user uuid.UUID) error {
	id := w.request.Context().SeedMBID
	if id == "" {
		return nil
	}
	var raw []byte
	var seed catalog.Seed
	err := tx.QueryRowContext(ctx, `SELECT m.record,COALESCE(a.bpm,0),COALESCE(a.camelot,'')
 FROM radio_media m JOIN radio_offers o USING(source_id)
 LEFT JOIN mb_acousticbrainz a ON a.recording_mbid=m.recording_id
 WHERE o.user_id=$1 AND m.recording_id=$2 AND o.expires_at>now()`, user, id).Scan(&raw, &seed.BPM, &seed.Camelot)
	if errors.Is(err, sql.ErrNoRows) {
		return catalog.ErrNotFound
	}
	if err != nil {
		return err
	}
	if err = json.Unmarshal(raw, &seed.Record); err != nil {
		return err
	}
	w.selected = []catalog.Seed{seed}
	w.excluded = append(w.excluded, id)
	return nil
}

// Apply the same listener and source checks before the local cutoff and
// when hydrating the combined pool. Index-only proposals may lack media.
const radioProposalEligible = `(m.retry_at IS NULL OR m.retry_at<=now())
 AND NOT EXISTS(SELECT 1 FROM user_library l JOIN tracks t ON t.id=l.track_id WHERE l.user_id=$1 AND t.mb_recording_id=z.id)
 AND NOT EXISTS(SELECT 1 FROM playlist_tracks pt JOIN tracks t ON t.id=pt.track_id WHERE pt.playlist_id=$3 AND t.mb_recording_id=z.id)
 AND NOT EXISTS(SELECT 1 FROM catalog_source_rejections x WHERE x.user_id=$1 AND x.recording_id=z.id AND x.source_id IN (m.source_id,m.provider_source))
 AND ((m.origin_id IS NULL AND EXISTS(SELECT 1 FROM radio_origins WHERE enabled AND expires_at>now() AND provider<>'local')) OR
 EXISTS(SELECT 1 FROM radio_origins p JOIN catalog_grants g ON g.source_id=m.source_id WHERE p.id=m.origin_id AND p.enabled AND p.expires_at>now() AND g.ready_at IS NOT NULL AND g.revoked_at IS NULL AND g.expires_at>now()))`

// Only immutable recording facts cross from discovery into the shared queue.
// Exclude failed matches before ranking, so they cannot starve the next page.
func (r *LibraryRepository) proposals(ctx context.Context, tx *sql.Tx, user uuid.UUID, w radioWindow, seeds []radio.Seed, existing []radio.Candidate) ([]radio.Candidate, error) {
	var records []catalog.Record
	if r.radioPool.index != nil {
		var err error
		records, err = r.radioDiscovery(ctx, tx, user, w, seeds, r.radioPool.index)
		if err != nil {
			return nil, err
		}
	}
	// A connected recording can be playable before it reaches the metadata
	// snapshot. Do not inspect another listener's Library or activity for this.
	artists := []string{}
	for _, s := range seeds {
		for id := range s.Features.VerifiedArtists {
			artists = append(artists, id.String())
		}
	}
	if len(artists) > 0 {
		rows, err := tx.QueryContext(ctx, `SELECT m.record FROM radio_media m JOIN radio_origins origin ON m.origin_id=origin.id
    CROSS JOIN LATERAL (SELECT m.recording_id AS id) z
    WHERE origin.provider='local' AND m.record->'artistMbids' ?| $2::text[]
    AND NOT (m.record->'artistMbids' ?| $4::text[]) AND m.recording_id <> ALL($5::uuid[])
    AND `+radioProposalEligible+`
    ORDER BY m.recording_id LIMIT $6`, user, pq.Array(artists), w.request.Context().PlaylistID,
			pq.Array(w.blocked), pq.Array(w.excluded), radio.CandidateLimit)
		if err != nil {
			return nil, err
		}
		defer rows.Close()
		var connected []catalog.Record
		for rows.Next() {
			var raw []byte
			var rec catalog.Record
			if err = rows.Scan(&raw); err == nil {
				err = json.Unmarshal(raw, &rec)
			}
			if err != nil {
				return nil, err
			}
			connected = append(connected, rec)
		}
		if err = rows.Err(); err != nil {
			return nil, err
		}
		records = append(connected, records...)
	}
	var ids []string
	seen := make(map[string]bool)
	for _, c := range existing {
		if c.Recording != nil {
			seen[c.Recording.MBID] = true
		}
	}
	room := radio.CandidateLimit - len(seen)
	byID := make(map[string]catalog.Record)
	for _, rec := range records {
		if len(ids) >= room {
			break
		}
		if seen[rec.MBID] || !radioFacts(rec) || slices.Contains(w.excluded, rec.MBID) || slices.ContainsFunc(rec.ArtistMBIDs, func(id string) bool { return slices.Contains(w.blocked, id) }) {
			continue
		}
		byID[rec.MBID] = rec
		ids = append(ids, rec.MBID)
		seen[rec.MBID] = true
	}
	if len(ids) == 0 {
		return nil, nil
	}
	rows, err := tx.QueryContext(ctx, `SELECT z.id,COALESCE(a.bpm,0),COALESCE(a.camelot,'')
 FROM unnest($2::uuid[]) WITH ORDINALITY z(id,pos)
 LEFT JOIN mb_acousticbrainz a ON a.recording_mbid=z.id
 LEFT JOIN radio_media m ON m.recording_id=z.id
 WHERE `+radioProposalEligible+`
 ORDER BY z.pos`, user, pq.Array(ids), w.request.Context().PlaylistID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []radio.Candidate
	for rows.Next() {
		var id string
		var c radio.Candidate
		if err = rows.Scan(&id, &c.Features.BPM, &c.Features.Camelot); err != nil {
			return nil, err
		}
		rec := byID[id]
		c.Proposal = &rec
		c.Recording = &catalog.Entry{Identity: rec.Identity}
		c.Title, c.Artist, c.Album, c.DurationMs = rec.Title, rec.Artist, rec.Album, rec.DurationMS
		r.applyRecording(&c.Features, rec)
		w.personalize(&c, rec)
		out = append(out, c)
	}
	return out, rows.Err()
}

func radioFacts(rec catalog.Record) bool {
	return rec.Kind == catalog.Song && !rec.Deleted && catalog.ValidID(rec.MBID) && strings.TrimSpace(rec.Artist) != "" && strings.TrimSpace(rec.Title) != "" && rec.DurationMS > 0 && rec.DurationMS <= 600000 && len(rec.ArtistMBIDs) > 0 && catalog.ValidID(rec.ArtistMBIDs[0])
}

// Admit only returned discoveries. Requests for the same recording converge
// before search, not just at the eventual storage write. Admission and skip
// promotion share a short transaction lock, regardless of playback order.
func (r *LibraryRepository) OfferRadio(ctx context.Context, user uuid.UUID, page []radio.Match) ([]radio.Match, error) {
	if user == uuid.Nil || r.radioPool == nil || len(page) > radio.MaxLimit {
		return nil, radio.ErrInvalidRequest
	}
	var records []catalog.Record
	for _, m := range page {
		if rec := m.Candidate.Proposal; rec != nil {
			records = append(records, *rec)
		}
	}
	admitted, err := r.radioPool.offer(ctx, user, records, false)
	if err != nil {
		return nil, err
	}
	return slices.DeleteFunc(page, func(m radio.Match) bool {
		c := m.Candidate
		if c.Proposal == nil {
			return false
		}
		id := admitted[c.Proposal.MBID]
		if id == "" {
			return true
		}
		c.Recording.SourceID = id
		c.Recording.CanSave = true
		return false
	}), nil
}

func (p *RadioPool) offer(ctx context.Context, user uuid.UUID, records []catalog.Record, preset bool) (map[string]string, error) {
	tx, err := p.db.BeginTx(ctx, nil)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	// Serialize short admission transactions only. No provider or object I/O.
	var queued, unsettled int
	if err = lockRadioAdmission(ctx, tx); err != nil {
		return nil, err
	}
	if err = tx.QueryRowContext(ctx, `SELECT count(*) FILTER (WHERE priority>0),count(*) FROM radio_media WHERE origin_id IS NULL`).Scan(&queued, &unsettled); err != nil {
		return nil, err
	}
	var connected bool
	if err = tx.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM radio_origins WHERE enabled AND expires_at>now() AND provider<>'local')`).Scan(&connected); err != nil {
		return nil, err
	}
	ids := make(map[string]string)
	var order []string
	for _, rec := range records {
		if ids[rec.MBID] != "" || !radioFacts(rec) {
			continue
		}
		// Carry provider-independent evidence only; never an arbitrary URL.
		data, err := json.Marshal(catalog.Record{Identity: rec.Identity, Credits: rec.Credits})
		if err != nil {
			return nil, err
		}
		if len(data) > 24576 {
			continue
		}
		var id string
		if connected && unsettled < 2048 {
			res, err := tx.ExecContext(ctx, `INSERT INTO radio_media(recording_id,record) VALUES ($1,$2) ON CONFLICT DO NOTHING`, rec.MBID, string(data))
			if err != nil {
				return nil, err
			}
			n, err := res.RowsAffected()
			if err != nil {
				return nil, err
			}
			unsettled += int(n)
		}
		priority := 0
		if preset && queued < 64 {
			priority = 1
		} else if !preset && len(order) < 2 && queued < 128 {
			priority = 2
		}
		err = tx.QueryRowContext(ctx, `UPDATE radio_media m SET touched_at=now(),
   requested_at=CASE WHEN priority=0 AND $3::smallint>0 THEN clock_timestamp() ELSE requested_at END,
   priority=CASE WHEN origin_id IS NULL THEN greatest(priority,$3) ELSE 0 END
   WHERE recording_id=$2 AND (retry_at IS NULL OR retry_at<=now())
   AND (record->>'durationMs')::int=$4 AND record->>'title'=$5 AND record->>'artist'=$6
   AND ((origin_id IS NULL AND $7) OR EXISTS (SELECT 1 FROM radio_origins p JOIN catalog_grants g ON g.source_id=m.source_id
      WHERE p.id=m.origin_id AND p.enabled AND p.expires_at>now() AND g.revoked_at IS NULL AND g.ready_at IS NOT NULL AND g.expires_at>now()))
   AND NOT EXISTS (SELECT 1 FROM catalog_source_rejections x WHERE x.user_id=$1 AND x.recording_id=m.recording_id AND x.source_id IN(m.source_id,m.provider_source))
   AND NOT EXISTS (SELECT 1 FROM user_library l JOIN tracks t ON t.id=l.track_id WHERE l.user_id=$1 AND t.mb_recording_id=m.recording_id)
   RETURNING source_id`, user, rec.MBID, priority, rec.DurationMS, rec.Title, rec.Artist, connected).Scan(&id)
		if errors.Is(err, sql.ErrNoRows) {
			continue
		}
		if err != nil {
			return nil, err
		}
		if priority > 0 {
			queued++
		}
		ids[rec.MBID] = id
		order = append(order, id)
	}
	for i, id := range order {
		var next any
		if !preset && i+1 < len(order) {
			next = order[i+1]
		}
		_, err = tx.ExecContext(ctx, `INSERT INTO radio_offers(user_id,source_id,expires_at,successor) VALUES ($1,$2,now()+interval '24 hours',$3)
   ON CONFLICT (user_id,source_id) DO UPDATE SET expires_at=excluded.expires_at,
   successor=CASE WHEN $4 THEN radio_offers.successor ELSE excluded.successor END`, user, id, next, preset)
		if err != nil {
			return nil, err
		}
	}
	if err = tx.Commit(); err != nil {
		return nil, err
	}
	p.wake()
	return ids, nil
}
