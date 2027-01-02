package metadataindex

import (
	"bytes"
	"compress/flate"
	"context"
	"database/sql"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"hash/crc32"
	"io"
	"slices"
	"strings"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
)

// Editions and their tracks are an optional part of the file. A reader that
// doesn't know them still searches it, and one that finds another version of
// them leaves release pages to MusicBrainz.
//
// Each release group is one compressed row that describes its editions, and
// each edition is one compressed row of tracks. Nothing searches them, so
// there is no row or index entry per track.
const tracklistSchema = `
CREATE TABLE tracklist_manifest(id INTEGER PRIMARY KEY CHECK(id=1), format, editions, tracks, feed);
CREATE TABLE edition_list(id INTEGER PRIMARY KEY, row BLOB NOT NULL);
CREATE TABLE tracklist(id INTEGER PRIMARY KEY, row BLOB NOT NULL);
CREATE TABLE merged(id INTEGER PRIMARY KEY, ids BLOB NOT NULL);
ALTER TABLE entity ADD COLUMN release_type;`

// rowKey places a row by the first 63 bits of its MusicBrainz ID. IDs are
// random, so this needs no second index. The row repeats the whole ID, and a
// build with two rows in one place fails.
func rowKey(id uuid.UUID) int64 { return int64(binary.BigEndian.Uint64(id[:8]) >> 1) }

// maxRow bounds what one damaged row can make a reader allocate.
const maxRow = 16 << 20

// Most rows are too short to compress well alone. This text is part of the
// format: changing a byte makes existing files unreadable.
const dictionary = `"disambiguation":"deluxe edition","disambiguation":"clean","disambiguation":"explicit","format":"Cassette","format":"12\" Vinyl","format":"Vinyl",` +
	`"status":"Pseudo-Release","status":"Promotion","status":"Bootleg","country":"DE","country":"GB","country":"JP","country":"US","country":"XE",` +
	`"first-release-date":"20","primary-type":"Other","primary-type":"Broadcast","primary-type":"EP","primary-type":"Single","primary-type":"Album",` +
	`"artist-credit":[{"name":"Various Artists","artist":{"id":"89ad4ac3-39f7-470e-963a-56509c546377","name":"Various Artists"}}],"releases":[{"id":"` +
	`","title":"","date":"20","country":"XW","status":"Official","media":[{"position":1,"format":"CD","track-count":1},{"position":1,"format":"Digital Media","track-count":1}]}]}` +
	`","release-group":"","media":[{"pregap":{"position":0,"number":"0","title":"[untitled]"},"data-tracks":[{"position":9,"number":"` +
	` (live) (remix) (feat. The Love You) (instrumental) (original mix)","length":1,"artist-credit":[{"name":"","joinphrase":" & ","artist":{"id":"","name":"` +
	`"}},{"name":"","joinphrase":" feat. ","artist":{"id":"","name":""}}],"recording":{"id":""}}]},{"tracks":[{"position":1,"number":"1","title":"","length":2,"recording":{"id":""}},{"position":`

// packer compresses rows one after another.
type packer struct {
	out bytes.Buffer
	w   *flate.Writer
}

func newPacker() (*packer, error) {
	p := &packer{}
	w, err := flate.NewWriterDict(&p.out, flate.BestCompression, []byte(dictionary))
	p.w = w
	return p, err
}

// pack ends each row with a checksum, because SQLite doesn't notice a flipped
// bit and a wrong title would pass for a real one.
func (p *packer) pack(row []byte) ([]byte, error) {
	p.out.Reset()
	p.w.Reset(&p.out)
	if _, err := p.w.Write(row); err != nil {
		return nil, err
	}
	if err := p.w.Close(); err != nil {
		return nil, err
	}
	return binary.BigEndian.AppendUint32(p.out.Bytes(), crc32.ChecksumIEEE(row)), nil
}

func unpack(packed []byte) ([]byte, error) {
	if len(packed) < 4 {
		return nil, errInvalid
	}
	body := len(packed) - 4
	r := flate.NewReaderDict(bytes.NewReader(packed[:body]), []byte(dictionary))
	row, err := io.ReadAll(io.LimitReader(r, maxRow+1))
	if err != nil || len(row) > maxRow || crc32.ChecksumIEEE(row) != binary.BigEndian.Uint32(packed[body:]) {
		return nil, errInvalid
	}
	return row, nil
}

// HasTracklists reports whether the file holds editions at all.
func (idx *Index) HasTracklists() bool { return idx.info.Editions > 0 }

// stored reads one row, following an ID that MusicBrainz has merged into
// another. It returns the ID the row is about.
func (idx *Index) stored(ctx context.Context, table string, id uuid.UUID) (uuid.UUID, []byte, error) {
	if !idx.HasTracklists() {
		return id, nil, catalog.ErrNotFound
	}
	var packed []byte
	query := `SELECT row FROM ` + table + ` WHERE id=?`
	err := idx.keyed.QueryRowContext(ctx, query, rowKey(id)).Scan(&packed)
	if errors.Is(err, sql.ErrNoRows) {
		var ids []byte
		if err = idx.keyed.QueryRowContext(ctx, `SELECT ids FROM merged WHERE id=?`, rowKey(id)).Scan(&ids); err == nil {
			if len(ids) != 32 {
				return id, nil, errInvalid
			}
			if uuid.UUID(ids[:16]) != id {
				return id, nil, catalog.ErrNotFound
			}
			id = uuid.UUID(ids[16:])
			err = idx.keyed.QueryRowContext(ctx, query, rowKey(id)).Scan(&packed)
		}
	}
	if errors.Is(err, sql.ErrNoRows) {
		return id, nil, catalog.ErrNotFound
	}
	if err != nil {
		return id, nil, fmt.Errorf("read %s: %w", table, err)
	}
	row, err := unpack(packed)
	if err == nil && !bytes.HasPrefix(row, rowStart(id)) {
		err = catalog.ErrNotFound // another ID in the same place
	}
	return id, row, err
}

func rowStart(id uuid.UUID) []byte { return []byte(`{"id":"` + id.String() + `",`) }

// BrowseReleaseGroupEditions answers as the MusicBrainz client does, with the
// age of the file. A retired group ID opens the group it was merged into.
func (idx *Index) BrowseReleaseGroupEditions(ctx context.Context, group uuid.UUID, limit, offset int) (*musicbrainz.DiscoverBrowsePage[musicbrainz.DiscoverEdition], error) {
	if group == uuid.Nil || limit < 1 || limit > musicbrainz.DiscoverBrowseMaxLimit || offset < 0 || offset > musicbrainz.DiscoverBrowseMaxOffset {
		return nil, musicbrainz.ErrInvalidDiscoverBrowse
	}
	_, row, err := idx.stored(ctx, "edition_list", group)
	if err != nil {
		return nil, err
	}
	stored, err := musicbrainz.ReadStoredGroup(row)
	if err != nil {
		return nil, fmt.Errorf("read editions: %w", err)
	}
	editions, err := stored.Editions()
	if err != nil {
		return nil, fmt.Errorf("read editions: %w", err)
	}
	from := min(offset, len(editions))
	to := min(from+limit, len(editions))
	rows := slices.Clone(editions[from:to])
	// MusicBrainz chooses a page by date, then lists it by ID.
	slices.SortFunc(rows, func(a, b musicbrainz.DiscoverEdition) int { return strings.Compare(a.ReleaseMBID, b.ReleaseMBID) })
	page := &musicbrainz.DiscoverBrowsePage[musicbrainz.DiscoverEdition]{Results: rows, Total: len(editions), Limit: limit, Offset: offset, IndexAsOf: &idx.info.AsOf}
	if to < len(editions) {
		page.Truncated = to > musicbrainz.DiscoverBrowseMaxOffset
		if page.HasMore = !page.Truncated; page.HasMore {
			page.NextOffset = &to
		}
	}
	return page, nil
}

// GetEditionTracklist answers as the MusicBrainz client does. A retired
// edition ID opens the edition it was merged into.
func (idx *Index) GetEditionTracklist(ctx context.Context, release uuid.UUID) (*musicbrainz.DiscoverEditionTracklist, error) {
	if release == uuid.Nil {
		return nil, musicbrainz.ErrInvalidDiscoverBrowse
	}
	_, tracks, err := idx.stored(ctx, "tracklist", release)
	if err != nil {
		return nil, err
	}
	var of struct {
		Group uuid.UUID `json:"release-group"`
	}
	if json.Unmarshal(tracks, &of) != nil {
		return nil, errInvalid
	}
	_, row, err := idx.stored(ctx, "edition_list", of.Group)
	if errors.Is(err, catalog.ErrNotFound) {
		err = errInvalid // an edition is never stored without its group
	}
	if err != nil {
		return nil, fmt.Errorf("read the edition's group: %w", err)
	}
	group, err := musicbrainz.ReadStoredGroup(row)
	if err != nil {
		return nil, fmt.Errorf("read the edition's group: %w", err)
	}
	list, err := group.Tracklist(tracks)
	if err != nil {
		return nil, fmt.Errorf("read tracklist: %w", err)
	}
	return list, nil
}
