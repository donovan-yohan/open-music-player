package metadataindex

import (
	"context"
	"database/sql"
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
)

// Build only publishes a new, complete generation. Never unlink, truncate or
// replace an output: SQLite immutable readers may be using the previous one.
func Build(ctx context.Context, path string, input io.Reader) (Receipt, error) {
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
	f, err := os.CreateTemp(filepath.Dir(path), ".metadata-*.sqlite")
	if err != nil {
		return Receipt{}, fmt.Errorf("create staging file: %w", err)
	}
	defer os.Remove(f.Name())
	if err := f.Close(); err != nil {
		return Receipt{}, fmt.Errorf("close staging file: %w", err)
	}
	info, err := populate(ctx, f.Name(), feed)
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

func populate(ctx context.Context, path string, feed *catalog.Feed) (Info, error) {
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
	m, err := stage(ctx, tx, feed)
	if err != nil {
		return Info{}, fmt.Errorf("stage metadata rows: %w", err)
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

func stage(ctx context.Context, tx *sql.Tx, feed *catalog.Feed) (Info, error) {
	entity, err := tx.PrepareContext(ctx, `INSERT INTO entity VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)`)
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
		if _, err := entity.ExecContext(ctx, id, r.Kind, mbid[:], r.Title, r.Artist, ids, r.Album, group,
			r.Version, r.DurationMS, r.ReleaseDate, r.Weight, strings.Join(r.Aliases, "\n")); err != nil {
			return fmt.Errorf("index metadata: %w", err)
		}
		_, err := words.ExecContext(ctx, id, tokens(r))
		return err
	})
	m.FeedSHA256, m.Count = feed.Digest, feed.Count
	return m, err
}
