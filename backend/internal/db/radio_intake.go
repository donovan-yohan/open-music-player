package db

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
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
	var id string
	err := d.QueryRowContext(ctx, `INSERT INTO radio_origins(provider,rights_ref,expires_at) VALUES ($1,$2,$3)
 ON CONFLICT (provider) WHERE enabled DO UPDATE SET enabled=true WHERE radio_origins.rights_ref=excluded.rights_ref AND radio_origins.expires_at=excluded.expires_at RETURNING id`, provider, rights, until).Scan(&id)
	return id, err
}

func (d *DB) DisconnectRadio(ctx context.Context, id string) error {
	if !catalog.ValidID(id) {
		return catalog.ErrInvalid
	}
	var marker int
	return d.QueryRowContext(ctx, `UPDATE radio_origins SET enabled=false WHERE id=$1 RETURNING 1`, id).Scan(&marker)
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
	var origin radioOrigin
	if err = p.db.QueryRowContext(ctx, `SELECT id,rights_ref,expires_at FROM radio_origins WHERE id=$1 AND provider='local' AND enabled AND expires_at>now()`, originID).Scan(&origin.id, &origin.rights, &origin.until); err != nil {
		return "", err
	}
	job := radioJob{lease: uuid.NewString(), song: catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: recording, Title: title, Artist: artist, ArtistMBIDs: []string{artistID}, DurationMS: int((int64(frames)*1000 + int64(rate)/2) / int64(rate))}}}
	raw, err := json.Marshal(job.song)
	if err != nil {
		return "", err
	}
	err = p.db.QueryRowContext(ctx, `INSERT INTO radio_media(recording_id,record,lease,lease_until) VALUES ($1,$2,$3,now()+interval '90 seconds')
 ON CONFLICT (recording_id) DO NOTHING RETURNING source_id`, recording, string(raw), job.lease).Scan(&job.source)
	if errors.Is(err, sql.ErrNoRows) {
		err = p.db.QueryRowContext(ctx, `SELECT m.source_id FROM radio_media m JOIN catalog_grants g USING(source_id)
   WHERE m.recording_id=$1 AND m.origin_id=$2 AND m.record=$3 AND g.source_file_hash=$4 AND g.revoked_at IS NULL AND g.ready_at IS NOT NULL AND g.expires_at>now()`, recording, origin.id, string(raw), sha).Scan(&job.source)
		return job.source, err
	}
	if err != nil {
		return "", err
	}
	if err = p.storeSong(ctx, job, origin, job.source, data); err != nil {
		return "", err
	}
	return job.source, nil
}
