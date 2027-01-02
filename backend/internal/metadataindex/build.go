package metadataindex

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
)

// Build only publishes a new, complete generation. Never unlink, truncate or
// replace an output: SQLite immutable readers may be using the previous one.
func Build(ctx context.Context, path string, input io.Reader) (Receipt, error) {
	return BuildWithTracklists(ctx, path, input, nil)
}

// BuildWithTracklists also stores every edition and its tracks. Both exports
// must come from the same state of the same mirror.
func BuildWithTracklists(ctx context.Context, path string, input, tracklists io.Reader) (Receipt, error) {
	if !filepath.IsAbs(path) || filepath.Clean(path) != path {
		return Receipt{}, errInvalid
	}
	if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
		return Receipt{}, errors.New("metadata output must be a new file")
	}
	feed, err := catalog.NewFeed(input)
	if err != nil || feed.Kind != "snapshot" {
		return Receipt{}, errors.New("a complete catalog snapshot is required")
	}
	var editions *catalog.Feed
	if tracklists != nil {
		if editions, err = catalog.NewTracklistFeed(tracklists); err != nil {
			return Receipt{}, fmt.Errorf("open tracklists: %w", err)
		}
		if editions.Sequence != feed.Sequence || !editions.AsOf.Equal(feed.AsOf) {
			return Receipt{}, errors.New("the catalog and the tracklists were exported at different times")
		}
	}
	f, err := os.CreateTemp(filepath.Dir(path), ".metadata-*.sqlite")
	if err != nil {
		return Receipt{}, fmt.Errorf("create staging file: %w", err)
	}
	defer os.Remove(f.Name())
	if err := f.Close(); err != nil {
		return Receipt{}, fmt.Errorf("close staging file: %w", err)
	}
	info, err := populate(ctx, f.Name(), feed, editions)
	if err != nil {
		return Receipt{}, err
	}
	sum, size, err := checksum(ctx, f.Name())
	if err != nil {
		return Receipt{}, fmt.Errorf("checksum staging file: %w", err)
	}
	if err := os.Chmod(f.Name(), 0440); err != nil {
		return Receipt{}, fmt.Errorf("seal staging file: %w", err)
	}
	if err := ctx.Err(); err != nil {
		return Receipt{}, err
	}
	if err := os.Link(f.Name(), path); err != nil {
		return Receipt{}, fmt.Errorf("publish metadata index: %w", err)
	}
	return Receipt{Info: info, Bytes: size, SHA256: sum}, nil
}

const schema = `
PRAGMA cache_size=-65536;
PRAGMA temp_store=FILE;
PRAGMA temp.cache_size=-65536;
CREATE TABLE manifest(id INTEGER PRIMARY KEY CHECK(id=1), format, sequence, as_of, count, artists, albums, songs, feed);
CREATE TABLE entity(id INTEGER PRIMARY KEY, kind, mbid, title, artist, credits, album, group_id, version, duration, released, weight, aliases);
CREATE TABLE recent(artist BLOB NOT NULL, day TEXT NOT NULL, entity INTEGER NOT NULL,
  PRIMARY KEY(artist, day DESC, entity)) WITHOUT ROWID;
CREATE TEMP TABLE pending(id INTEGER PRIMARY KEY, words TEXT NOT NULL);
CREATE VIRTUAL TABLE terms USING fts5(words, content='', detail=none, columnsize=0, tokenize="ascii tokenchars '._~'");`

func populate(ctx context.Context, path string, feed, editions *catalog.Feed) (Info, error) {
	db, err := database(path, false)
	if err != nil {
		return Info{}, err
	}
	defer db.Close()
	if _, err := db.ExecContext(ctx, schema); err != nil {
		return Info{}, fmt.Errorf("create index schema: %w", err)
	}
	tx, err := db.BeginTx(ctx, nil)
	if err != nil {
		return Info{}, fmt.Errorf("begin index transaction: %w", err)
	}
	defer tx.Rollback()
	var tracklists Info
	if editions != nil {
		if tracklists, err = stageTracklists(ctx, tx, editions); err != nil {
			return Info{}, fmt.Errorf("stage tracklists: %w", err)
		}
	}
	m, err := stage(ctx, tx, feed, editions != nil)
	if err != nil {
		return Info{}, fmt.Errorf("stage metadata rows: %w", err)
	}
	m.Editions, m.Tracks, m.TracklistsSHA256 = tracklists.Editions, tracklists.Tracks, tracklists.TracklistsSHA256
	if editions != nil && tracklists.Albums != m.Albums {
		return Info{}, fmt.Errorf("%d release groups have editions, but the catalog has %d", tracklists.Albums, m.Albums)
	}
	var duplicate bool
	if err := tx.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM entity GROUP BY kind,mbid HAVING count(*)>1)`).Scan(&duplicate); err != nil {
		return Info{}, fmt.Errorf("check unique metadata identities: %w", err)
	}
	if duplicate {
		return Info{}, errors.New("duplicate metadata identity")
	}
	// FTS gets a single monotone stream. Inserting unsorted postings per
	// record creates millions of tiny segments during a global rebuild.
	if _, err := tx.ExecContext(ctx, `CREATE UNIQUE INDEX artist_name ON entity(mbid) WHERE kind='artist';
INSERT INTO terms(rowid,words) SELECT id,words FROM pending ORDER BY id;
DROP TABLE pending;
INSERT INTO terms(terms) VALUES('optimize');
INSERT INTO terms(terms) VALUES('integrity-check');`); err != nil {
		return Info{}, fmt.Errorf("build and check search indexes: %w", err)
	}
	_, err = tx.ExecContext(ctx, `INSERT INTO manifest VALUES(1,?,?,?,?,?,?,?,?)`, format, m.Sequence,
		m.AsOf.Format(time.RFC3339Nano), m.Count, m.Artists, m.Albums, m.Songs, m.FeedSHA256)
	if err != nil {
		return Info{}, fmt.Errorf("write index manifest: %w", err)
	}
	if err := tx.Commit(); err != nil {
		return Info{}, fmt.Errorf("commit index transaction: %w", err)
	}
	// Pack the staging file before sealing it. FTS segment merges leave
	// free pages that would otherwise travel with every immutable copy.
	if _, err := db.ExecContext(ctx, "VACUUM"); err != nil {
		return Info{}, fmt.Errorf("compact index: %w", err)
	}
	return m, nil
}

func stage(ctx context.Context, tx *sql.Tx, feed *catalog.Feed, typed bool) (Info, error) {
	columns := `?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13`
	if typed {
		columns += `,(SELECT name FROM temp.album_type WHERE id=?14 AND ?2='album')`
	}
	entity, err := tx.PrepareContext(ctx, `INSERT INTO entity VALUES(`+columns+`)`)
	if err != nil {
		return Info{}, err
	}
	defer entity.Close()
	words, err := tx.PrepareContext(ctx, `INSERT INTO pending VALUES(?,?)`)
	if err != nil {
		return Info{}, err
	}
	defer words.Close()
	recent, err := tx.PrepareContext(ctx, `INSERT INTO recent VALUES(?,?,?)`)
	if err != nil {
		return Info{}, err
	}
	defer recent.Close()
	m := Info{Revision: feed.Revision}
	floor := m.AsOf.UTC().AddDate(0, 0, -90).Format(time.DateOnly)
	err = feed.Read(func(r catalog.Record) error {
		if feed.Count >= math.MaxUint32 {
			return errors.New("too many metadata rows")
		}
		// Highest evidence first, then the unique feed position. The query
		// engine can stop at a fixed shortlist even for a very common word.
		id := (int64(1_000_000_000-r.Weight) << 32) | (feed.Count + 1)
		switch r.Kind {
		case catalog.Artist:
			m.Artists++
		case catalog.Album:
			m.Albums++
		case catalog.Song:
			m.Songs++
		}
		mbid := uuid.MustParse(r.MBID)
		var group []byte
		if r.AlbumMBID != "" {
			u := uuid.MustParse(r.AlbumMBID)
			group = u[:]
		}
		ids := make([]byte, 0, 16*len(r.ArtistMBIDs))
		for _, artist := range r.ArtistMBIDs {
			u := uuid.MustParse(artist)
			ids = append(ids, u[:]...)
			if r.Kind == catalog.Song && r.ReleaseDate >= floor {
				if _, err := recent.ExecContext(ctx, u[:], r.ReleaseDate, id); err != nil {
					return fmt.Errorf("index recent recording: %w", err)
				}
			}
		}
		row := []any{id, r.Kind, mbid[:], r.Title, r.Artist, ids, r.Album, group,
			r.Version, r.DurationMS, r.ReleaseDate, r.Weight, strings.Join(r.Aliases, "\n")}
		if typed {
			row = append(row, rowKey(mbid))
		}
		if _, err := entity.ExecContext(ctx, row...); err != nil {
			return fmt.Errorf("index metadata: %w", err)
		}
		_, err := words.ExecContext(ctx, id, tokens(r))
		return err
	})
	m.FeedSHA256, m.Count = feed.Digest, feed.Count
	return m, err
}

// stageTracklists packs each row as it arrives, then writes them in key order
// so the tables are built front to back.
func stageTracklists(ctx context.Context, tx *sql.Tx, feed *catalog.Feed) (Info, error) {
	var m Info
	if _, err := tx.ExecContext(ctx, tracklistSchema+`
CREATE TEMP TABLE album_type(id INTEGER PRIMARY KEY, name TEXT NOT NULL);
CREATE TEMP TABLE packed(id INTEGER NOT NULL, tracks INTEGER NOT NULL, row BLOB NOT NULL);`); err != nil {
		return m, fmt.Errorf("create tracklist schema: %w", err)
	}
	types, err := tx.PrepareContext(ctx, `INSERT INTO temp.album_type VALUES(?,?)`)
	if err != nil {
		return m, err
	}
	rows, err := tx.PrepareContext(ctx, `INSERT INTO temp.packed VALUES(?,?,?)`)
	if err != nil {
		return m, err
	}
	merged, err := tx.PrepareContext(ctx, `INSERT INTO merged VALUES(?,?)`)
	if err != nil {
		return m, err
	}
	p, err := newPacker()
	if err != nil {
		return m, err
	}
	group := new(musicbrainz.StoredGroup) // the one whose editions follow
	err = feed.Lines(func(b []byte) error {
		var line struct {
			Group   json.RawMessage `json:"group"`
			Release json.RawMessage `json:"release"`
			Merged  []uuid.UUID     `json:"merged"`
		}
		var about struct {
			ID   uuid.UUID `json:"id"`
			Type string    `json:"primary-type"`
		}
		invalid := fmt.Errorf("invalid tracklist row %d", feed.Count+1)
		if json.Unmarshal(b, &line) != nil {
			return invalid
		}
		row := []byte(line.Release)
		switch {
		case len(line.Merged) == 2:
			_, err := merged.ExecContext(ctx, rowKey(line.Merged[0]), append(line.Merged[0][:], line.Merged[1][:]...))
			return err
		case line.Group != nil:
			row = line.Group
			var err error
			if group, err = musicbrainz.ReadStoredGroup(row); err != nil || json.Unmarshal(row, &about) != nil {
				return invalid
			}
			if _, err := group.Editions(); err != nil {
				return invalid
			}
			if _, err := types.ExecContext(ctx, rowKey(about.ID), about.Type); err != nil {
				return fmt.Errorf("place release group %s: %w", about.ID, err)
			}
			m.Albums++
		default:
			list, err := group.Tracklist(row)
			if err != nil || json.Unmarshal(row, &about) != nil {
				return invalid
			}
			m.Editions++
			m.Tracks += int64(list.TrackCount)
		}
		if !bytes.HasPrefix(row, rowStart(about.ID)) {
			return invalid
		}
		packed, err := p.pack(row)
		if err == nil {
			_, err = rows.ExecContext(ctx, rowKey(about.ID), line.Group == nil, packed)
		}
		return err
	})
	if err != nil {
		return m, err
	}
	m.TracklistsSHA256 = feed.Digest
	if _, err := tx.ExecContext(ctx, `INSERT INTO edition_list SELECT id,row FROM temp.packed WHERE NOT tracks ORDER BY id;
INSERT INTO tracklist SELECT id,row FROM temp.packed WHERE tracks ORDER BY id;
DROP TABLE temp.packed;`); err != nil {
		return m, fmt.Errorf("write tracklists: %w", err)
	}
	if _, err := tx.ExecContext(ctx, `INSERT INTO tracklist_manifest VALUES(1,?,?,?,?)`, tracklistFormat, m.Editions, m.Tracks, m.TracklistsSHA256); err != nil {
		return m, fmt.Errorf("write tracklist manifest: %w", err)
	}
	return m, nil
}
