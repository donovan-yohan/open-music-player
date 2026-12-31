package db

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
)

// A household copy can be shared without exposing who asked for it. The
// listener still needs a current offer, an active origin, and the exact grant.
const offeredIdentity = ` FROM radio_media m JOIN radio_offers o ON o.source_id=m.source_id
 JOIN radio_origins p ON p.id=m.origin_id
 WHERE o.user_id=$1 AND m.recording_id=$2 AND o.expires_at>clock_timestamp()
 AND p.enabled AND p.expires_at>clock_timestamp()`

// A rejection is visible for Undo even when it bars the underlying upload.
const offeredRecording = offeredIdentity + `
 AND NOT EXISTS(SELECT 1 FROM catalog_source_rejections x WHERE x.user_id=$1
  AND x.recording_id=m.recording_id AND x.source_id=m.provider_source)`

// Both players recheck a copy after buffering. Do not require a publication
// to observe it, or mint a grant from the metadata index as a fallback.
func (p *RadioPool) Presented(ctx context.Context, user uuid.UUID, id string, base catalog.Sources, prior error) (catalog.Sources, error) {
	if p == nil || (prior != nil && !errors.Is(prior, catalog.ErrNotFound) && !errors.Is(prior, catalog.ErrUnpublished)) {
		return base, prior
	}
	tx, err := p.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true, Isolation: sql.LevelRepeatableRead})
	if err != nil {
		return catalog.Sources{}, err
	}
	defer tx.Rollback()
	var data []byte
	var source string
	err = tx.QueryRowContext(ctx, `SELECT m.record,m.source_id `+offeredIdentity, user, id).Scan(&data, &source)
	if errors.Is(err, sql.ErrNoRows) {
		return base, prior
	}
	if err != nil {
		return catalog.Sources{}, err
	}
	var rec catalog.Record
	if err = json.Unmarshal(data, &rec); err != nil {
		return catalog.Sources{}, err
	}
	if prior != nil {
		base = catalog.Sources{Recording: catalog.Entry{Identity: rec.Identity}, Sources: []catalog.Source{}, HiddenSources: []catalog.HiddenSource{}}
		if err = libraryCopies(ctx, tx, user, &base); err != nil {
			return catalog.Sources{}, err
		}
		if err = sourceLinks(ctx, tx, user, &base, rec, nil); err != nil {
			return catalog.Sources{}, err
		}
	}
	a, err := playbackGrant(ctx, tx, user, id, source)
	if err != nil && !errors.Is(err, catalog.ErrNotFound) {
		return catalog.Sources{}, err
	}
	if err == nil {
		save := a.CanSave && base.Recording.TrackID == 0
		info := catalog.CopyAudio{Origin: "catalog", Format: "mp3", SizeBytes: a.Size, SampleRateHz: a.Rate, DurationMS: int((int64(a.Frames)*1000 + int64(a.Rate)/2) / int64(a.Rate))}
		base.Sources = append(base.Sources, catalog.Source{SourceID: source, Provider: "catalog", Match: "authorized", CanSave: save, Audio: &info})
		if base.Recording.SourceID == "" {
			base.Recording.SourceID = source
			base.Recording.CanSave = save
		}
	}
	return base, tx.Commit()
}
