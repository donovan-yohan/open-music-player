package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"io"
	"os"
	"time"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/db"
)

const radioUsage = "catalog-admin radio-status | radio-connect -provider local|youtube|soundcloud -rights REF -expires RFC3339 -allow-save | radio-disconnect -origin UUID | radio-attach -origin UUID -mbid UUID -artist-mbid UUID -title TITLE -artist NAME -sha256 HEX < approved.mp3"

type radioCommand struct {
	origin, provider, rights, expiry, mbid, artistID, title, artist, digest string
	save                                                                    bool
}

func (r *radioCommand) flags(op string, f *flag.FlagSet) {
	switch op {
	case "radio-connect":
		f.StringVar(&r.provider, "provider", "", "household source")
		f.StringVar(&r.rights, "rights", "", "operator authorization reference")
		f.StringVar(&r.expiry, "expires", "", "exclusive end time")
		f.BoolVar(&r.save, "allow-save", false, "permit permanent retention by household members")
	case "radio-attach":
		f.StringVar(&r.mbid, "mbid", "", "recording UUID")
		f.StringVar(&r.artistID, "artist-mbid", "", "artist UUID")
		f.StringVar(&r.title, "title", "", "song title")
		f.StringVar(&r.artist, "artist", "", "artist name")
		f.StringVar(&r.digest, "sha256", "", "reviewed digest of the full audio on stdin")
		fallthrough
	case "radio-disconnect":
		f.StringVar(&r.origin, "origin", "", "exact connected origin UUID")
	}
}

func (r radioCommand) run(ctx context.Context, d *db.DB, op string, env func(string) string, in io.Reader, out *json.Encoder) error {
	switch op {
	case "radio-status":
		var status []byte
		err := d.QueryRowContext(ctx, `SELECT json_build_object('origins',(SELECT coalesce(json_agg(json_build_object('id',id,'provider',provider,'expires',expires_at) ORDER BY provider),'[]') FROM radio_origins WHERE enabled AND expires_at>now()),
   'queued',count(*) FILTER (WHERE priority>0),'coolingOff',count(*) FILTER(WHERE retry_at>now()),
   'retained',count(g.track_id),'cachedBytes',coalesce(sum(g.file_size_bytes) FILTER(WHERE g.track_id IS NULL),0))
   FROM radio_media m LEFT JOIN catalog_grants g USING(source_id)`).Scan(&status)
		if err != nil {
			return errors.New("cannot read radio status; verify server migration")
		}
		return out.Encode(json.RawMessage(status))
	case "radio-connect":
		expires, err := time.Parse(time.RFC3339, r.expiry)
		if err != nil || !r.save {
			return errors.New(radioUsage)
		}
		id, err := d.ConnectRadio(ctx, r.provider, r.rights, expires)
		if err != nil {
			return errors.New("radio origin not confirmed; check rights, expiry and radio-status")
		}
		return out.Encode(map[string]any{"origin": id, "provider": r.provider, "expires": expires})
	case "radio-disconnect":
		if d.DisconnectRadio(ctx, r.origin) != nil {
			return errors.New("radio disconnect not confirmed; inspect radio-status")
		}
		return out.Encode(map[string]any{"origin": r.origin, "enabled": false})
	case "radio-attach":
		if in == nil || !validPin(r.digest) || !catalog.ValidID(r.mbid) || !catalog.ValidID(r.artistID) || !catalog.ValidID(r.origin) {
			return errors.New(radioUsage)
		}
		if f, ok := in.(*os.File); ok {
			defer context.AfterFunc(ctx, func() { f.Close() })()
		}
		data, err := io.ReadAll(io.LimitReader(in, catalog.MaxSongBytes+1))
		if err != nil {
			return errors.New("cannot read approved audio")
		}
		objects, err := storageFromEnv(env)
		if err != nil {
			return err
		}
		id, err := db.NewRadioPool(d, nil, objects, nil, nil).AttachRadio(ctx, r.origin, r.mbid, r.artistID, r.title, r.artist, "sha256:"+r.digest, data)
		if err != nil {
			return errors.New("radio intake not confirmed; check identity, local origin, digest and gapless MP3")
		}
		return out.Encode(map[string]string{"sourceId": id, "mbid": r.mbid})
	}
	return errors.New(radioUsage)
}
