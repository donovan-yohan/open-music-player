// Package metadataindex reads a sealed, public-only search snapshot. It has no
// application database, account, audio storage or provider connections.
package metadataindex

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"time"

	_ "modernc.org/sqlite"

	"github.com/openmusicplayer/backend/internal/catalog"
)

const (
	format          = "soundq-metadata-v1"
	tracklistFormat = "soundq-tracklists-v1"
)

var errInvalid = errors.New("invalid SoundQ metadata index")

type Info struct {
	catalog.Revision
	Count      int64  `json:"count"`
	Artists    int64  `json:"artists"`
	Albums     int64  `json:"albums"`
	Songs      int64  `json:"songs"`
	FeedSHA256 string `json:"feedSha256"`

	// All zero in a file without tracklists.
	Editions         int64  `json:"editions,omitempty"`
	Tracks           int64  `json:"tracks,omitempty"`
	TracklistsSHA256 string `json:"tracklistsSha256,omitempty"`
}

type Receipt struct {
	Info
	SHA256 string `json:"sha256"`
	Bytes  int64  `json:"bytes"`
}

type Index struct {
	db      *sql.DB       // searches
	turns   chan struct{} // one for each search that can run
	keyed   *sql.DB       // single rows by key, which never wait behind a search
	info    Info
	columns string // what a search reads of each row
}

func (idx *Index) Close() error { return errors.Join(idx.db.Close(), idx.keyed.Close()) }
func (idx *Index) Info() Info   { return idx.info }

// A search for a few common words keeps a core busy for a good part of a
// second, so more searches at once than the server has cores only slow each
// other down. Every connection has its own page cache of up to 8 MiB.
const searchConnections = 2

// turn waits until a search can run, in order of arrival. A search reads
// several times. If each read waited for its own connection, searches that
// start together would all end late instead of the first ones in time.
func (idx *Index) turn(ctx context.Context) (done func(), err error) {
	select {
	case idx.turns <- struct{}{}:
		return func() { <-idx.turns }, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// database allows one connection. Canceling a read stops it and frees its
// connection for the next one.
func database(path string, readOnly bool) (*sql.DB, error) {
	if !filepath.IsAbs(path) || filepath.Clean(path) != path {
		return nil, errInvalid
	}
	file, err := os.Lstat(path)
	if err != nil || !file.Mode().IsRegular() {
		return nil, errInvalid
	}
	u := url.URL{Scheme: "file", Path: filepath.ToSlash(path)}
	q := url.Values{"mode": {"rw"}, "_pragma": {"trusted_schema(OFF)", "mmap_size(0)"}}
	if readOnly {
		q.Set("mode", "ro")
		q.Set("immutable", "1")
		q.Add("_pragma", "query_only(ON)")
		q.Add("_pragma", "cache_size(-8192)")
	}
	u.RawQuery = q.Encode()
	db, err := sql.Open("sqlite", u.String())
	if err != nil {
		return nil, fmt.Errorf("open metadata database: %w", err)
	}
	db.SetMaxOpenConns(1)
	return db, nil
}

// Open checks the manifest, not every page. The operator verifies the digest
// before binding this immutable file; server startup must not scan gigabytes.
func Open(ctx context.Context, path string) (*Index, error) {
	db, err := database(path, true)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(searchConnections)
	db.SetMaxIdleConns(searchConnections)
	var m Info
	var version, stamp string
	err = db.QueryRowContext(ctx, `SELECT format,sequence,as_of,count,artists,albums,songs,feed FROM manifest WHERE id=1`).Scan(
		&version, &m.Sequence, &stamp, &m.Count, &m.Artists, &m.Albums, &m.Songs, &m.FeedSHA256)
	if err != nil {
		db.Close()
		return nil, fmt.Errorf("read index manifest: %w", err)
	}
	asOf, timeErr := time.Parse(time.RFC3339Nano, stamp)
	digest, digestErr := hex.DecodeString(m.FeedSHA256)
	if version != format || timeErr != nil || asOf.IsZero() || m.Sequence <= 0 || m.Count <= 0 ||
		m.Artists < 0 || m.Albums < 0 || m.Songs < 0 || m.Count != m.Artists+m.Albums+m.Songs || digestErr != nil || len(digest) != sha256.Size {
		db.Close()
		return nil, errInvalid
	}
	m.AsOf = asOf.UTC()
	keyed, err := database(path, true)
	if err != nil {
		db.Close()
		return nil, err
	}
	idx := &Index{db: db, turns: make(chan struct{}, searchConnections), keyed: keyed, info: m, columns: fields + ",NULL"}
	if err := idx.openTracklists(ctx); err != nil {
		idx.Close()
		return nil, err
	}
	return idx, nil
}

// openTracklists leaves out a part this reader doesn't know. The rest of the
// file is still good, and MusicBrainz can answer for the editions.
func (idx *Index) openTracklists(ctx context.Context) error {
	var known bool
	if err := idx.db.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE name='tracklist_manifest')`).Scan(&known); err != nil || !known {
		return err
	}
	var version, feed string
	var editions, tracks int64
	if err := idx.db.QueryRowContext(ctx, `SELECT format,editions,tracks,feed FROM tracklist_manifest WHERE id=1`).Scan(&version, &editions, &tracks, &feed); err != nil {
		return fmt.Errorf("read tracklist manifest: %w", err)
	}
	if version == tracklistFormat {
		idx.info.Editions, idx.info.Tracks, idx.info.TracklistsSHA256 = editions, tracks, feed
		idx.columns = fields + ",e.release_type"
	}
	return nil
}

func checksum(ctx context.Context, path string) (string, int64, error) {
	before, err := os.Lstat(path)
	if err != nil || !before.Mode().IsRegular() {
		return "", 0, errInvalid
	}
	f, err := os.Open(path)
	if err != nil {
		return "", 0, err
	}
	defer f.Close()
	h := sha256.New()
	buf := make([]byte, 1<<20)
	for {
		if err := ctx.Err(); err != nil {
			return "", 0, err
		}
		n, err := f.Read(buf)
		h.Write(buf[:n])
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return "", 0, err
		}
	}
	after, err := f.Stat()
	if err != nil || !os.SameFile(before, after) || before.Size() != after.Size() || !before.ModTime().Equal(after.ModTime()) {
		return "", 0, errInvalid
	}
	return hex.EncodeToString(h.Sum(nil)), after.Size(), nil
}

// Verify checks the entire file against a separately received build receipt.
func Verify(ctx context.Context, path, expected string) (Receipt, error) {
	sum, size, err := checksum(ctx, path)
	if err != nil {
		return Receipt{}, fmt.Errorf("checksum metadata index: %w", err)
	}
	if sum != expected {
		return Receipt{}, errInvalid
	}
	idx, err := Open(ctx, path)
	if err != nil {
		return Receipt{}, err
	}
	defer idx.Close()
	return Receipt{Info: idx.Info(), Bytes: size, SHA256: sum}, nil
}
