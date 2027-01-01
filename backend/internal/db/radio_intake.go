package db

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
)

// These are operator operations, deliberately not HTTP endpoints. A provider
// credential or a successful manual audition never opts a server into radio.
func (d *DB) ConnectRadio(ctx context.Context, provider, rights string, until time.Time) (string, error) {
	if (provider != "local" && provider != "youtube" && provider != "soundcloud") || len(rights) > 256 || strings.TrimSpace(rights) == "" || strings.IndexFunc(rights, unicode.IsControl) >= 0 || !until.After(time.Now()) {
		return "", catalog.ErrInvalid
	}
	tx, err := d.BeginTx(ctx, nil)
	if err != nil {
		return "", err
	}
	defer tx.Rollback()
	if err = retireRadioOrigins(ctx, tx, ""); err != nil {
		return "", err
	}
	var id string
	err = tx.QueryRowContext(ctx, `INSERT INTO radio_origins(provider,rights_ref,expires_at) VALUES ($1,$2,$3)
 ON CONFLICT (provider) WHERE enabled DO UPDATE SET enabled=true WHERE radio_origins.rights_ref=excluded.rights_ref AND radio_origins.expires_at=excluded.expires_at RETURNING id`, provider, rights, until).Scan(&id)
	if err != nil {
		return "", err
	}
	return id, tx.Commit()
}

// RadioStatus reports the same temporary byte charge used at admission,
// including unresolved writes and excluding downloads retained by Discover.
func (d *DB) RadioStatus(ctx context.Context) (json.RawMessage, error) {
	var status []byte
	err := d.QueryRowContext(ctx, `SELECT json_build_object(
   'origins',(SELECT coalesce(json_agg(json_build_object('id',id,'provider',provider,'expires',expires_at)
     ORDER BY provider),'[]') FROM radio_origins WHERE enabled AND expires_at>now()),
   'queued',count(*) FILTER (WHERE priority>0),'coolingOff',count(*) FILTER(WHERE retry_at>now()),
   'retained',count(g.track_id),'cachedBytes',`+radioCacheBytes+`)
   FROM radio_media m LEFT JOIN catalog_grants g USING(source_id)`).Scan(&status)
	if err != nil {
		return nil, fmt.Errorf("read radio status: %w", err)
	}
	return status, nil
}

func (d *DB) DisconnectRadio(ctx context.Context, id string) error {
	if !catalog.ValidID(id) {
		return catalog.ErrInvalid
	}
	return d.retireRadio(ctx, id)
}

// AttachRadio admits operator-provided music into the same cache without
// depending on a complete database publication. Never open a listener's
// upload, attach an arbitrary object key, replace a recording, or grant a Save
// by title. All display metadata is supplied alongside the reviewed file.
func (p *RadioPool) AttachRadio(ctx context.Context, originID, recording, artistID, title, artist, sha string, data []byte) (string, error) {
	valid := func(s string) bool {
		return utf8.ValidString(s) && strings.TrimSpace(s) != "" && strings.TrimSpace(s) == s && len(s) <= 500 && strings.IndexFunc(s, unicode.IsControl) < 0
	}
	if !catalog.ValidID(originID) || !catalog.ValidID(recording) || !catalog.ValidID(artistID) || !valid(title) || !valid(artist) {
		return "", catalog.ErrInvalid
	}
	rate, frames, err := catalog.Inspect(data, sha)
	if err != nil {
		return "", err
	}
	if err = p.db.retireRadio(ctx, ""); err != nil {
		return "", err
	}
	var origin radioOrigin
	if err = p.db.QueryRowContext(ctx, `SELECT id,rights_ref,expires_at FROM radio_origins WHERE id=$1 AND provider='local' AND enabled AND expires_at>now()`, originID).Scan(&origin.id, &origin.rights, &origin.until); err != nil {
		return "", err
	}
	job := radioJob{lease: uuid.NewString(), song: catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: recording, Title: title, Artist: artist, ArtistMBIDs: []string{artistID}, DurationMS: int((int64(frames)*1000 + int64(rate)/2) / int64(rate))}}}
	raw, err := json.Marshal(job.song)
	if err != nil {
		return "", err
	}
	// A manually supplied file can fill a pending or failed search, never
	// replace a ready recording or take over an active upload. Preserve the
	// original credits and duration so outstanding offers stay exact.
	const matches = `m.record->>'title'=$4 AND m.record->>'artist'=$5 AND m.record->'artistMbids'->>0=$6
 AND abs((m.record->>'durationMs')::bigint-$7)<=least((m.record->>'durationMs')::bigint/50,2000)`
	err = p.db.QueryRowContext(ctx, `INSERT INTO radio_media AS m(recording_id,record,lease,lease_until) VALUES ($1,$2,$3,now()+interval '90 seconds')
 ON CONFLICT (recording_id) DO UPDATE SET lease=excluded.lease,lease_until=excluded.lease_until
 WHERE m.origin_id IS NULL AND (m.lease_until IS NULL OR m.lease_until<=now()) AND `+matches+`
 RETURNING m.source_id,m.record`, recording, string(raw), job.lease, title, artist, artistID, job.song.DurationMS).Scan(&job.source, &raw)
	if errors.Is(err, sql.ErrNoRows) {
		err = p.db.QueryRowContext(ctx, `SELECT m.source_id FROM radio_media m JOIN catalog_grants g USING(source_id)
   WHERE m.recording_id=$1 AND m.origin_id=$2 AND g.source_file_hash=$3 AND g.revoked_at IS NULL AND g.ready_at IS NOT NULL AND g.expires_at>now()
   AND `+matches, recording, origin.id, sha, title, artist, artistID, job.song.DurationMS).Scan(&job.source)
		return job.source, err
	}
	if err != nil {
		return "", err
	}
	if err = json.Unmarshal(raw, &job.song); err == nil {
		err = p.storeLocalSong(ctx, job, origin, data)
	}
	if err != nil {
		release, cancel := context.WithTimeout(context.WithoutCancel(ctx), 2*time.Second)
		defer cancel()
		_, cleanupErr := p.db.ExecContext(release, `UPDATE radio_media SET lease=NULL,lease_until=NULL
   WHERE source_id=$1 AND lease=$2 AND origin_id IS NULL`, job.source, job.lease)
		return "", errors.Join(err, cleanupErr)
	}
	return job.source, nil
}
