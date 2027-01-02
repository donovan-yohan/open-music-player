package metadataindex

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strconv"
	"strings"

	"github.com/openmusicplayer/backend/internal/catalog"
)

// Selections keeps row numbers only for the lifetime of one lookup. V1 has no
// MBID index for recordings or release groups. Never scan the snapshot again
// to resolve a pick, or make its numeric row ID part of a song's identity.
type Selections struct {
	index *Index
	ids   map[string]int64
}

func (idx *Index) Selections() *Selections {
	return &Selections{index: idx, ids: make(map[string]int64)}
}

func (s *Selections) Reference(mbid string) (string, error) {
	id := s.ids[mbid]
	if id <= 0 {
		return "", errInvalid
	}
	return fmt.Sprintf("%s.%016x", s.index.info.FeedSHA256, id), nil
}

func (idx *Index) SourceSearch(ctx context.Context, kind, text string, limit, offset int) (catalog.Page, error) {
	if kind != catalog.Song && kind != catalog.Album {
		return catalog.Page{}, catalog.ErrInvalid
	}
	selected := idx.Selections()
	rows, err := idx.find(ctx, kind, text, "", limit, offset, selected.ids)
	if err != nil {
		return catalog.Page{}, err
	}
	page := catalog.Page{Revision: idx.info.Revision, Results: []catalog.Entry{}, HasMore: rows.More}
	for _, r := range rows.Rows {
		ref, err := selected.Reference(r.MBID)
		if r.Kind != kind || err != nil {
			return catalog.Page{}, errInvalid
		}
		page.Results = append(page.Results, catalog.Entry{Identity: r.Identity, IndexRef: ref})
	}
	return page, nil
}

// An index reference locates one public row. It is neither identity nor
// authorization. Never reinterpret an old selection in a replacement feed.
func (idx *Index) SourceRecord(ctx context.Context, kind, mbid, ref string) (catalog.Record, error) {
	digest, raw, ok := strings.Cut(ref, ".")
	id, err := strconv.ParseInt(raw, 16, 64)
	if !ok || len(digest) != 64 || strings.Trim(digest, "0123456789abcdef") != "" ||
		len(raw) != 16 || err != nil || id <= 0 || fmt.Sprintf("%016x", id) != raw ||
		(kind != catalog.Song && kind != catalog.Album) || !catalog.ValidID(mbid) {
		return catalog.Record{}, catalog.ErrInvalid
	}
	if digest != idx.info.FeedSHA256 {
		return catalog.Record{}, catalog.ErrChanged
	}
	row := idx.keyed.QueryRowContext(ctx, `SELECT `+idx.columns+` FROM entity e WHERE e.id=?`, id)
	record, err := scan(row, nil)
	if errors.Is(err, sql.ErrNoRows) || err == nil && (record.Kind != kind || record.MBID != mbid) {
		return catalog.Record{}, catalog.ErrChanged
	}
	return record, err
}
