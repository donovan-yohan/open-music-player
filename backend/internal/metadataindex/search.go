package metadataindex

import (
	"context"
	"database/sql"
	"encoding/hex"
	"slices"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/romaji"
	"github.com/openmusicplayer/backend/internal/textfold"
)

type Page struct {
	Rows []catalog.Record
	More bool
}

// Keep artists, release groups and recordings in separate token namespaces.
func prefix(kind string) string {
	switch kind {
	case catalog.Artist:
		return "a"
	case catalog.Album:
		return "g"
	case catalog.Song:
		return "s"
	}
	return ""
}

func titleToken(prefix, key string) string {
	if textfold.Words(key) == "" {
		return prefix + "p" + hex.EncodeToString([]byte(key))
	}
	return prefix + "t" + strings.ReplaceAll(key, " ", "_")
}

func tokens(r catalog.Record) string {
	key, terms := r.Keys()
	p := prefix(r.Kind)
	for i, term := range terms {
		terms[i] = p + "w" + term
	}
	for _, id := range r.ArtistMBIDs {
		terms = append(terms, artistToken(p, id))
	}
	return strings.Join(append(terms, titleToken(p, key)), " ")
}

func artistToken(p, id string) string { return p + "i" + strings.ReplaceAll(id, "-", "") }

func match(p, key string, partial bool) string {
	words := strings.Fields(textfold.Words(key))
	if len(words) == 0 {
		return ""
	}
	plain := strings.Join(words, "")
	terms := make([]string, 0, len(words))
	for i, word := range words {
		term := `"` + p + "w" + word + `"`
		if partial && i == len(words)-1 {
			term += "*"
		}
		// Reading a common word's rows again costs as much as the first time.
		if !slices.Contains(terms, term) {
			terms = append(terms, term)
		}
	}
	q := strings.Join(terms, " AND ")
	if !strings.ContainsFunc(plain, func(c rune) bool { return c < 'a' || c > 'z' }) {
		loose := romaji.Loosen(plain)
		switch {
		case len(loose) >= romaji.MinPrefix:
			q += ` OR "` + p + "w~" + loose + `"*`
		case len(words) == 1 && len(loose) >= romaji.MinWhole:
			q += ` OR "` + p + "w~" + loose + romaji.Whole + `"`
		}
	}
	return q
}

const fields = `e.id,e.kind,e.mbid,e.title,e.artist,e.credits,e.album,e.group_id,e.version,e.duration,e.released,e.weight,e.aliases`

func scan(rows interface{ Scan(...any) error }, ids map[string]int64) (catalog.Record, error) {
	var r catalog.Record
	var id int64
	var mbid, credits, group []byte
	var aliases string
	var releaseType sql.NullString
	if err := rows.Scan(&id, &r.Kind, &mbid, &r.Title, &r.Artist, &credits, &r.Album, &group, &r.Version, &r.DurationMS,
		&r.ReleaseDate, &r.Weight, &aliases, &releaseType); err != nil {
		return r, err
	}
	if len(mbid) != 16 || len(credits)%16 != 0 || len(credits) > 128*16 || len(group) != 0 && len(group) != 16 {
		return r, errInvalid
	}
	r.MBID, r.ReleaseType = uuid.UUID(mbid).String(), releaseType.String
	if ids != nil {
		ids[r.MBID] = id
	}
	if len(group) > 0 {
		r.AlbumMBID = uuid.UUID(group).String()
	}
	for len(credits) > 0 {
		r.ArtistMBIDs = append(r.ArtistMBIDs, uuid.UUID(credits[:16]).String())
		credits = credits[16:]
	}
	if aliases != "" {
		r.Aliases = strings.Split(aliases, "\n")
	}
	return r, nil
}

const maxResults = 500

// Search ranks a fixed shortlist before slicing so later pages neither repeat
// earlier winners nor change the pool. Exact titles get their own small lane.
func (idx *Index) Search(ctx context.Context, kind, text string, limit, offset int) (Page, error) {
	return idx.find(ctx, kind, text, "", limit, offset, nil)
}

// ArtistTitles scopes the postings by credited identity before the shortlist.
// A name match in the credit alone cannot satisfy a title search.
func (idx *Index) ArtistTitles(ctx context.Context, artist, kind, text string, limit int) (Page, error) {
	if !catalog.ValidID(artist) || kind != catalog.Song && kind != catalog.Album {
		return Page{}, catalog.ErrInvalid
	}
	return idx.find(ctx, kind, text, artist, limit, 0, nil)
}

func (idx *Index) find(ctx context.Context, kind, text, artist string, limit, offset int, ids map[string]int64) (Page, error) {
	p := prefix(kind)
	if p == "" || limit < 1 || limit > 100 || offset < 0 || offset >= maxResults || !utf8.ValidString(text) ||
		len(text) > 512 || strings.ContainsFunc(text, unicode.IsControl) || len(strings.Fields(text)) > 24 {
		return Page{}, catalog.ErrInvalid
	}
	key := textfold.Words(text)
	if key == "" {
		key = textfold.Fold(strings.TrimSpace(text))
	}
	if key == "" || len(strings.Fields(key)) > 32 {
		return Page{}, catalog.ErrInvalid
	}
	done, err := idx.turn(ctx)
	if err != nil {
		return Page{}, err
	}
	defer done()
	exact := `"` + titleToken(p, key) + `"`
	q := match(p, key, false)
	if q == "" {
		q = exact
	}
	lookup := func(expr string) ([]catalog.Hit, error) {
		if artist == "" {
			return idx.search(ctx, expr, exact, ids)
		}
		scope := `"` + artistToken(p, artist) + `" AND `
		hits, err := idx.search(ctx, scope+"("+expr+")", scope+exact, ids)
		return slices.DeleteFunc(hits, func(h catalog.Hit) bool {
			if !slices.Contains(h.Record.ArtistMBIDs, artist) {
				return true
			}
			for _, title := range append(slices.Clone(h.Record.Aliases), h.Record.Title) {
				if strings.Contains(" "+textfold.Words(title), " "+key) || textfold.Fold(title) == key {
					return false
				}
			}
			return true
		}), err
	}
	hits, err := lookup(q)
	if err != nil {
		return Page{}, err
	}
	if len(hits) == 0 && q != exact && utf8.RuneCountInString(key) >= 3 {
		hits, err = lookup(match(p, key, true))
		if err != nil {
			return Page{}, err
		}
	}
	if len(hits) == 0 && artist == "" && q != exact && utf8.RuneCountInString(key) <= 48 {
		near := (catalog.Phrase{Key: key, Terms: q}).NearTitles()
		if len(near) > 0 {
			for i, title := range near {
				near[i] = `"` + titleToken(p, title) + `"`
			}
			hits, err = lookup(strings.Join(near, " OR "))
			if err != nil {
				return Page{}, err
			}
		}
	}
	catalog.Rank(hits, key)
	n := min(maxResults, len(hits))
	end := min(offset+limit, n)
	page := Page{More: end < n}
	for _, hit := range hits[min(offset, n):end] {
		page.Rows = append(page.Rows, hit.Record)
	}
	return page, ctx.Err()
}

func (idx *Index) search(ctx context.Context, q, exact string, ids map[string]int64) ([]catalog.Hit, error) {
	return idx.lanes(ctx, ids, lane{q, 500}, lane{exact, 64})
}

// A lane is one text match and how many of its best-attested rows to read.
type lane struct {
	match string
	limit int
}

// One statement reads every lane, so several kinds cost one wait for the
// connection. A row found by more than one lane is returned once.
func (idx *Index) lanes(ctx context.Context, ids map[string]int64, lanes ...lane) ([]catalog.Hit, error) {
	if len(lanes) == 0 {
		return nil, nil
	}
	var parts []string
	var args []any
	for _, l := range lanes {
		parts = append(parts, `SELECT rowid FROM (SELECT rowid FROM terms WHERE terms MATCH ? ORDER BY rowid LIMIT ?)`)
		args = append(args, l.match, l.limit)
	}
	rows, err := idx.db.QueryContext(ctx, `WITH candidates(rowid) AS (`+strings.Join(parts, " UNION ")+`)
SELECT `+idx.columns+` FROM candidates c JOIN entity e ON e.id=c.rowid`, args...)
	if err != nil {
		return nil, err
	}
	return readHits(rows, ids)
}

func readHits(rows *sql.Rows, ids map[string]int64) ([]catalog.Hit, error) {
	defer rows.Close()
	var hits []catalog.Hit
	for rows.Next() {
		r, err := scan(rows, ids)
		if err != nil {
			return nil, err
		}
		hits = append(hits, catalog.Hit{Record: r, Entry: catalog.Entry{Identity: r.Identity, ReleaseType: r.ReleaseType}})
	}
	return hits, rows.Err()
}

// Recent only reads recording-level dates for the exact credited artist IDs.
// Bound each artist before union, then deduplicate collaborations before LIMIT.
func (idx *Index) Recent(ctx context.Context, artists []string, from, through time.Time, limit int) (Page, error) {
	return (&Selections{index: idx}).Recent(ctx, artists, from, through, limit)
}

func (s *Selections) Recent(ctx context.Context, artists []string, from, through time.Time, limit int) (Page, error) {
	idx := s.index
	start, end := from.UTC().Format(time.DateOnly), through.UTC().Format(time.DateOnly)
	if len(artists) == 0 || len(artists) > 5 || start > end || limit < 1 || limit > 200 ||
		start < idx.info.AsOf.AddDate(0, 0, -90).Format(time.DateOnly) {
		return Page{}, catalog.ErrInvalid
	}
	var parts []string
	var args []any
	for _, id := range artists {
		if !catalog.ValidID(id) {
			return Page{}, catalog.ErrInvalid
		}
		u := uuid.MustParse(id)
		parts = append(parts, `SELECT * FROM (SELECT entity,day FROM recent WHERE artist=? AND day BETWEEN ? AND ? ORDER BY day DESC,entity LIMIT ?)`)
		args = append(args, u[:], start, end, limit+1)
	}
	rows, err := idx.db.QueryContext(ctx, `WITH found AS (`+strings.Join(parts, " UNION ")+`)
SELECT `+idx.columns+` FROM found f JOIN entity e ON e.id=f.entity ORDER BY f.day DESC,f.entity LIMIT ?`, append(args, limit+1)...)
	if err != nil {
		return Page{}, err
	}
	defer rows.Close()
	var page Page
	for rows.Next() {
		r, err := scan(rows, s.ids)
		if err != nil {
			return Page{}, err
		}
		if len(page.Rows) == limit {
			page.More = true
			break
		}
		page.Rows = append(page.Rows, r)
	}
	return page, rows.Err()
}

// ArtistName resolves the canonical display name, never the first string in
// Record.Credits: alternate spellings there are not positionally paired IDs.
func (idx *Index) ArtistName(ctx context.Context, artist string) (string, error) {
	if !catalog.ValidID(artist) {
		return "", catalog.ErrInvalid
	}
	id := uuid.MustParse(artist)
	var name string
	err := idx.keyed.QueryRowContext(ctx, `SELECT title FROM entity WHERE kind='artist' AND mbid=?`, id[:]).Scan(&name)
	return name, err
}
