package db

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"reflect"
	"strings"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
)

func libraryCopies(ctx context.Context, tx *sql.Tx, user uuid.UUID, reply *catalog.Sources) error {
	mbid := reply.Recording.MBID
	rows, err := tx.QueryContext(ctx, `SELECT a.id,COALESCE(a.codec,''),COALESCE(a.source_type,''),
 COALESCE(a.file_size_bytes,0),COALESCE(a.duration_ms,0),COALESCE(a.bitrate_kbps,0),COALESCE(a.sample_rate_hz,0)
 FROM (VALUES ('song', $2::uuid)) e(kind,mbid)
 CROSS JOIN LATERAL (SELECT t.id,t.codec,t.source_type,t.file_size_bytes,t.duration_ms,t.bitrate_kbps,t.sample_rate_hz `+ownedCatalogTrack+`
 ORDER BY t.id LIMIT 32) a ORDER BY a.id`, user, mbid)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var track int64
		var a catalog.CopyAudio
		if err := rows.Scan(&track, &a.Format, &a.Origin, &a.SizeBytes, &a.DurationMS, &a.BitrateKbps, &a.SampleRateHz); err != nil {
			return err
		}
		if reply.Recording.TrackID == 0 {
			reply.Recording.TrackID = track
		}
		s := catalog.LibrarySource(mbid, track)
		a.Format = strings.ToLower(a.Format)
		switch a.Format {
		case "mp3", "flac", "opus", "vorbis", "aac", "alac", "wav", "aiff":
		default:
			a.Format = ""
		}
		switch a.Origin {
		case "youtube", "soundcloud", "catalog":
		default:
			a.Origin = ""
		}
		if a.SizeBytes < 0 || a.SizeBytes > 1<<40 {
			a.SizeBytes = 0
		}
		if a.DurationMS < 0 || a.DurationMS > 86400000 {
			a.DurationMS = 0
		}
		if a.BitrateKbps < 0 || a.BitrateKbps > 20000 {
			a.BitrateKbps = 0
		}
		if a.SampleRateHz < 0 || a.SampleRateHz > 768000 {
			a.SampleRateHz = 0
		}
		if a != (catalog.CopyAudio{}) {
			s.Audio = &a
		}
		reply.Sources = append(reply.Sources, s)
	}
	return rows.Err()
}

// Sources is evaluated again *after* any requested online lookup. A result
// based on changed public facts cannot be applied to the replacement entry.
func (r *CatalogRepository) Sources(ctx context.Context, user uuid.UUID, mbid string, observed *catalog.Record, extra []catalog.Source) (catalog.Sources, error) {
	if user == uuid.Nil || !catalog.ValidID(mbid) {
		return catalog.Sources{}, catalog.ErrInvalid
	}
	reply := catalog.Sources{Sources: []catalog.Source{}, HiddenSources: []catalog.HiddenSource{}}
	_, err := r.read(ctx, func(tx *sql.Tx) error {
		var body []byte
		err := tx.QueryRowContext(ctx, `SELECT record FROM catalog_entries WHERE kind='song' AND mbid=$1`, mbid).Scan(&body)
		if errors.Is(err, sql.ErrNoRows) {
			return catalog.ErrNotFound
		}
		if err != nil {
			return err
		}
		var record catalog.Record
		if err = json.Unmarshal(body, &record); err != nil {
			return err
		}
		if observed != nil && !reflect.DeepEqual(*observed, record) {
			return catalog.ErrChanged
		}
		reply.Recording.Identity = record.Identity
		if err := libraryCopies(ctx, tx, user, &reply); err != nil {
			return err
		}
		grants, err := tx.QueryContext(ctx, `SELECT a.source_id,a.can_save,a.file_size_bytes,a.sample_rate,
 (a.frames::bigint * 1000 + a.sample_rate/2)/a.sample_rate FROM catalog_entries e
 CROSS JOIN LATERAL (SELECT g.source_id,g.can_save,g.file_size_bytes,g.sample_rate,g.frames `+activeGrant+`)
 a WHERE e.kind='song' AND e.mbid=$2 ORDER BY a.can_save DESC,a.source_id LIMIT 32`, user, mbid)
		if err != nil {
			return err
		}
		defer grants.Close()
		for grants.Next() {
			a := &catalog.CopyAudio{Format: "mp3", Origin: "catalog"}
			s := catalog.Source{Provider: "catalog", Match: "authorized", Audio: a}
			if err = grants.Scan(&s.SourceID, &s.CanSave, &a.SizeBytes, &a.SampleRateHz, &a.DurationMS); err != nil {
				return err
			}
			s.CanSave = s.CanSave && reply.Recording.TrackID == 0
			if reply.Recording.SourceID == "" {
				reply.Recording.SourceID = s.SourceID
				reply.Recording.CanSave = s.CanSave
			}
			reply.Sources = append(reply.Sources, s)
		}
		if err = grants.Err(); err != nil {
			return err
		}
		return sourceLinks(ctx, tx, user, &reply, record, extra)
	})
	if err != nil {
		return catalog.Sources{}, err
	}
	return reply, nil
}

// IndexSources joins verified Library copies only. A snapshot is not a
// publication and cannot issue grants, save rights or a playback fallback.
func (r *CatalogRepository) IndexSources(ctx context.Context, user uuid.UUID, item catalog.Record, ref string, extra []catalog.Source) (catalog.Sources, error) {
	if user == uuid.Nil || item.Kind != catalog.Song || !catalog.ValidID(item.MBID) || ref == "" {
		return catalog.Sources{}, catalog.ErrInvalid
	}
	tx, err := r.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true, Isolation: sql.LevelRepeatableRead})
	if err != nil {
		return catalog.Sources{}, err
	}
	defer tx.Rollback()
	if _, err := readPublication(ctx, tx); err == nil {
		return catalog.Sources{}, catalog.ErrChanged
	} else if !errors.Is(err, catalog.ErrUnpublished) {
		return catalog.Sources{}, err
	}
	reply := catalog.Sources{Recording: catalog.Entry{Identity: item.Identity, IndexRef: ref}, Sources: []catalog.Source{}, HiddenSources: []catalog.HiddenSource{}}
	if err := libraryCopies(ctx, tx, user, &reply); err != nil {
		return catalog.Sources{}, err
	}
	if err := sourceLinks(ctx, tx, user, &reply, item, extra); err != nil {
		return catalog.Sources{}, err
	}
	return reply, tx.Commit()
}

func sourceLinks(ctx context.Context, tx *sql.Tx, user uuid.UUID, reply *catalog.Sources, record catalog.Record, extra []catalog.Source) error {
	mbid := record.MBID
	hidden, err := tx.QueryContext(ctx, `SELECT source_id,rejection_id,label FROM catalog_source_rejections WHERE user_id=$1 AND recording_id=$2 ORDER BY rejected_at DESC,source_id LIMIT 128`, user, mbid)
	if err != nil {
		return err
	}
	defer hidden.Close()
	seen := make(map[string]bool)
	for hidden.Next() {
		var item catalog.HiddenSource
		if err = hidden.Scan(&item.SourceID, &item.RejectionID, &item.Label); err != nil {
			return err
		}
		seen[item.SourceID] = true
		if reply.Recording.IndexRef == "" {
			reply.HiddenSources = append(reply.HiddenSources, item)
		}
	}
	if err = hidden.Err(); err != nil {
		return err
	}
	// A provider may rediscover a linked video. Keep the stronger match
	// and its original URL, attaching public labels only to that same key.
	links := make(map[string]int)
	add := func(s catalog.Source) {
		if seen[s.SourceID] {
			return
		}
		if i, ok := links[s.SourceID]; ok {
			current := &reply.Sources[i]
			if current.UploadTitle == "" && s.UploadTitle != "" {
				current.UploadTitle, current.Uploader, current.DurationMS = s.UploadTitle, s.Uploader, s.DurationMS
			}
			return
		}
		links[s.SourceID] = len(reply.Sources)
		reply.Sources = append(reply.Sources, s)
	}
	for _, raw := range record.SourceURLs {
		if s, ok := catalog.Link(mbid, raw, true); ok {
			add(s)
		}
	}
	for _, link := range extra {
		if s, ok := catalog.Link(mbid, link.URL, link.Match == "linked"); ok {
			if link.Match == "candidate" {
				s.UploadTitle, s.Uploader, s.DurationMS = link.UploadTitle, link.Uploader, link.DurationMS
			}
			add(s)
		}
	}
	return nil
}

// Serialize a rejection with a concurrent Keep for this account/recording.
func lockCatalogChoice(ctx context.Context, tx *sql.Tx, user uuid.UUID, mbid string) error {
	_, err := tx.ExecContext(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1,1))`, user.String()+":"+mbid)
	return err
}

func (r *CatalogRepository) Reject(ctx context.Context, user uuid.UUID, mbid, source, label string) error {
	if user == uuid.Nil || !catalog.ValidID(mbid) || !catalog.ValidID(source) || label == "" || len(label) > 192 {
		return catalog.ErrInvalid
	}
	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err = lockCatalogChoice(ctx, tx, user, mbid); err != nil {
		return err
	}
	// Already presented evidence is checked by the handler. Keep account growth
	// bounded even when one external adapter constantly rotates upload IDs.
	res, err := tx.ExecContext(ctx, `INSERT INTO catalog_source_rejections(user_id,recording_id,source_id,label)
 SELECT $1,$2,$3,$4 WHERE (EXISTS(SELECT 1 FROM catalog_entries WHERE kind='song' AND mbid=$2)
   OR EXISTS(SELECT 1 `+offeredRecording+` AND m.source_id=$3)) AND
 (SELECT COUNT(*) FROM catalog_source_rejections WHERE user_id=$1 AND recording_id=$2)<128
 ON CONFLICT DO NOTHING`, user, mbid, source, label)
	if err != nil {
		return err
	}
	n, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if n == 0 {
		var already bool
		if err = tx.QueryRowContext(ctx, `SELECT EXISTS (SELECT 1 FROM catalog_source_rejections WHERE user_id=$1 AND recording_id=$2 AND source_id=$3)`, user, mbid, source).Scan(&already); err != nil {
			return err
		}
		if !already {
			return catalog.ErrChanged
		}
	}
	return tx.Commit()
}

// A preference is not a grant. Undo can remove this exact rejection, never
// a later hide from another device or a withdrawal of the underlying source.
func (r *CatalogRepository) RestoreSource(ctx context.Context, user uuid.UUID, mbid, source, rejection string) error {
	if user == uuid.Nil || !catalog.ValidID(mbid) || !catalog.ValidID(source) || !catalog.ValidID(rejection) {
		return catalog.ErrInvalid
	}
	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err = lockCatalogChoice(ctx, tx, user, mbid); err != nil {
		return err
	}
	var current string
	err = tx.QueryRowContext(ctx, `SELECT rejection_id FROM catalog_source_rejections WHERE user_id=$1 AND recording_id=$2 AND source_id=$3`, user, mbid, source).Scan(&current)
	if errors.Is(err, sql.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	if current != rejection {
		return catalog.ErrChanged
	}
	if _, err = tx.ExecContext(ctx, `DELETE FROM catalog_source_rejections WHERE user_id=$1 AND recording_id=$2 AND source_id=$3 AND rejection_id=$4`, user, mbid, source, rejection); err != nil {
		return err
	}
	return tx.Commit()
}
