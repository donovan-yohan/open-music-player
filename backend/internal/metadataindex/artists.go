package metadataindex

import (
	"context"
	"unicode/utf8"

	"github.com/openmusicplayer/backend/internal/catalog"
)

// UniqueArtist counts folded canonical titles, not aliases or ranked search
// hits. Callers must still compare the returned credit with the original name.
func (idx *Index) UniqueArtist(ctx context.Context, name string) (catalog.Record, bool, error) {
	if !utf8.ValidString(name) || len(name) > 512 {
		return catalog.Record{}, false, catalog.ErrInvalid
	}
	key, _ := (catalog.Record{Identity: catalog.Identity{Title: name}}).Keys()
	if key == "" {
		return catalog.Record{}, false, nil
	}
	artists, err := idx.postings(ctx, titleToken(prefix(catalog.Artist), key), 2, nil)
	if err != nil || len(artists) != 1 || artists[0].Kind != catalog.Artist {
		return catalog.Record{}, false, err
	}
	return artists[0], true, nil
}

func (s *Selections) RecordingsByArtist(ctx context.Context, artist string, limit int) ([]catalog.Record, error) {
	if !catalog.ValidID(artist) || limit < 1 || limit > maxResults {
		return nil, catalog.ErrInvalid
	}
	return s.index.postings(ctx, artistToken(prefix(catalog.Song), artist), limit, s.ids)
}

// The builder orders row IDs by decreasing evidence, then input position.
func (idx *Index) postings(ctx context.Context, token string, limit int, ids map[string]int64) ([]catalog.Record, error) {
	rows, err := idx.db.QueryContext(ctx, `SELECT `+idx.columns+` FROM entity e WHERE e.id IN
 (SELECT rowid FROM terms WHERE terms MATCH ? ORDER BY rowid LIMIT ?) ORDER BY e.id`, `"`+token+`"`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []catalog.Record
	for rows.Next() {
		r, err := scan(rows, ids)
		if err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}
