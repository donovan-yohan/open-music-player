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

// v1 snapshots have no recording or release-group MBID index. Keep the integer
// primary key from the ranked shortlist, as text even on 53-bit clients.
func (idx *Index) SourceSearch(ctx context.Context, kind, text string, limit, offset int) (catalog.Page, error) {
	if kind != catalog.Song && kind != catalog.Album {
		return catalog.Page{}, catalog.ErrInvalid
	}
	ids := make(map[string]int64)
	rows, err := idx.find(ctx, kind, text, "", limit, offset, ids)
	if err != nil {
		return catalog.Page{}, err
	}
	page := catalog.Page{Revision: idx.info.Revision, Results: []catalog.Entry{}, HasMore: rows.More}
	for _, r := range rows.Rows {
		if r.Kind != kind || ids[r.MBID] <= 0 {
			return catalog.Page{}, errInvalid
		}
		page.Results = append(page.Results, catalog.Entry{Identity: r.Identity, IndexRef: fmt.Sprintf("%s.%016x", idx.info.FeedSHA256, ids[r.MBID])})
	}
	return page, nil
}

// An index reference locates one public row. It is neither identity nor
// authorization. Never reinterpret an old selection in a replacement feed.
func (idx *Index) SourceRecord(ctx context.Context, kind, mbid, ref string) (catalog.Record, error) {
	digest, raw, ok := strings.Cut(ref, ".")
	id, err := strconv.ParseInt(raw, 16, 64)
	if !ok || len(digest) != 64 || len(raw) != 16 || err != nil || id <= 0 || fmt.Sprintf("%016x", id) != raw ||
		(kind != catalog.Song && kind != catalog.Album) || !catalog.ValidID(mbid) {
		return catalog.Record{}, catalog.ErrInvalid
	}
	if digest != idx.info.FeedSHA256 {
		return catalog.Record{}, catalog.ErrChanged
	}
	row := idx.db.QueryRowContext(ctx, `SELECT `+fields+` FROM entity e WHERE e.id=?`, id)
	record, err := scan(row, nil)
	if errors.Is(err, sql.ErrNoRows) || err == nil && (record.Kind != kind || record.MBID != mbid) {
		return catalog.Record{}, catalog.ErrChanged
	}
	return record, err
}
