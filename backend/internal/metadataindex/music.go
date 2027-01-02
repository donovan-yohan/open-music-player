package metadataindex

import (
	"context"
	"slices"
	"strings"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/textfold"
)

// Music answers a listener typing in Discover, so unlike Search it reads every
// kind in one pass, finishes a partly typed word and grades the best match.
// The pool depends on the words alone, never the page, so pages don't shift.
func (idx *Index) Music(ctx context.Context, s catalog.Search) (catalog.Page, error) {
	query, err := s.Query()
	if err != nil || s.AlbumMBID != "" || s.Releases || s.ArtistMBID != "" && s.Kind != catalog.Song && s.Kind != catalog.Album {
		return catalog.Page{}, catalog.ErrInvalid
	}
	done, err := idx.turn(ctx)
	if err != nil {
		return catalog.Page{}, err
	}
	defer done()
	key := query.Key
	selected := idx.Selections()
	var hits []catalog.Hit
	switch {
	case key == "":
		hits, err = selected.byArtist(ctx, s.Kind, s.ArtistMBID, s.Offset+s.Limit+1)
	case s.ArtistMBID != "":
		hits, err = selected.artistTitles(ctx, s.Kind, s.ArtistMBID, key)
	default:
		hits, err = selected.music(ctx, s.Kind, key)
	}
	if err != nil {
		return catalog.Page{}, err
	}
	rows, match := catalog.Leading(hits, s.Kind, key)
	page := catalog.Page{Revision: idx.info.Revision, Results: []catalog.Entry{}, Match: match}
	end := min(s.Offset+s.Limit, len(rows))
	for _, h := range rows[min(s.Offset, len(rows)):end] {
		if h.Entry.Kind == catalog.Song {
			if h.Entry.IndexRef, err = selected.Reference(h.Entry.MBID); err != nil {
				return catalog.Page{}, err
			}
		}
		page.Results = append(page.Results, h.Entry)
	}
	page.HasMore = end < len(rows) && end <= catalog.MaxOffset
	return page, ctx.Err()
}

// The row order knows only the weight. Read well past the last page before
// sorting, so the newest of many equal rows is found; prolific composers have
// tens of thousands.
const artistList = 2000

func (s *Selections) byArtist(ctx context.Context, kind, artist string, limit int) ([]catalog.Hit, error) {
	rows, err := s.index.db.QueryContext(ctx, `SELECT `+s.index.columns+` FROM entity e WHERE e.id IN
 (SELECT rowid FROM terms WHERE terms MATCH ? ORDER BY rowid LIMIT ?)
 ORDER BY e.weight DESC,e.released DESC,e.title,e.mbid LIMIT ?`, `"`+artistToken(prefix(kind), artist)+`"`, artistList, limit)
	if err != nil {
		return nil, err
	}
	return readHits(rows, s.ids)
}

// Every tab ranks the same rows, so Songs agrees with All. 200 per kind is
// enough to fill the last page a client can ask for.
const shortlist = 200

// The index has no prefix postings: finding every word that starts with "ro"
// takes seconds. Titles are single tokens, so the start of a title is cheap.
func titlePrefix(p, key string) string { return `"` + titleToken(p, key) + `"*` }

// typed reports whether every word is there, allowing for an unfinished last one.
func typed(key string, texts ...string) bool {
	words := strings.Fields(key)
	for i, word := range words {
		if i < len(words)-1 {
			word += " "
		}
		if !slices.ContainsFunc(texts, func(s string) bool { return strings.Contains(" "+textfold.Words(s)+" ", " "+word) }) {
			return false
		}
	}
	return true
}

func (s *Selections) music(ctx context.Context, kind, key string) ([]catalog.Hit, error) {
	asked := key
	// Every search reads all kinds, then shows the one asked for: "aespa" in
	// Songs means the songs by aespa, not songs that happen to be called that.
	kinds := []string{catalog.Artist, catalog.Album, catalog.Song}
	if kind == catalog.Artist {
		kinds = kinds[:1]
	}
	var hits []catalog.Hit
	seen := make(map[string]bool)
	read := func(keep func(catalog.Record) bool, lanes ...lane) (int, error) {
		found, err := s.index.lanes(ctx, s.ids, lanes...)
		added := len(hits)
		for _, h := range found {
			if id := h.Record.Kind + h.Record.MBID; !seen[id] && (keep == nil || keep(h.Record)) {
				seen[id] = true
				hits = append(hits, h)
			}
		}
		return added, err
	}

	var lanes []lane
	for _, k := range kinds {
		p := prefix(k)
		lanes = append(lanes, lane{`"` + titleToken(p, key) + `"`, 64})
		if q := match(p, key, false); q != "" {
			lanes = append(lanes, lane{q, shortlist})
		}
	}
	if _, err := read(nil, lanes...); err != nil {
		return nil, err
	}
	catalog.Rank(hits, key)

	// Whole words found a title or a title and its artist. Otherwise the last
	// word is probably unfinished: "abbey ro", "taylor swif".
	if folded := textfold.Words(key); folded != "" && (len(hits) == 0 || !hits[0].Answers(key)) {
		lanes = lanes[:0]
		rest, last := "", folded
		if i := strings.LastIndexByte(folded, ' '); i >= 0 {
			rest, last = folded[:i], folded[i+1:]
		}
		for _, k := range kinds {
			p := prefix(k)
			// Three letters can start half a million titles. Two Hangul or
			// Han characters are already a name, so count bytes.
			if len(folded) > 3 {
				lanes = append(lanes, lane{titlePrefix(p, folded), shortlist})
			}
			if k == catalog.Artist && len(last) > 2 {
				// Few enough names to look inside them: "beatl".
				lanes = append(lanes, lane{match(p, folded, true), 64})
			}
			// If the last word repeats another, the first read had these too.
			if k != catalog.Artist && rest != "" && !slices.Contains(strings.Fields(rest), last) {
				lanes = append(lanes, lane{match(p, rest, false), shortlist})
			}
		}
		if len(lanes) > 0 {
			if _, err := read(func(r catalog.Record) bool {
				return typed(folded, append([]string{r.Title, r.Artist, r.Version}, r.Aliases...)...)
			}, lanes...); err != nil {
				return nil, err
			}
			catalog.Rank(hits, key)
		}
	}

	real := len(hits) // what follows are corrections

	// One slipped key. Rank by the corrected name, so "radiohaed" lists
	// Radiohead's music, but let the caller grade what was really typed.
	if (len(hits) == 0 || !hits[0].Starts(key)) && len([]rune(key)) <= 48 {
		near := (catalog.Phrase{Key: key, Terms: key}).NearTitles()
		lanes = lanes[:0]
		for _, k := range kinds {
			if textfold.Words(key) == "" || len(near) == 0 {
				break
			}
			var names []string
			for _, title := range near {
				names = append(names, `"`+titleToken(prefix(k), title)+`"`)
				if k == catalog.Artist {
					names = append(names, `"`+titleToken(prefix(k), "the "+title)+`"`)
				}
			}
			lanes = append(lanes, lane{strings.Join(names, " OR "), 64})
		}
		if len(lanes) > 0 {
			from, err := read(nil, lanes...)
			if err != nil {
				return nil, err
			}
			best := 0
			for i := from; i < len(hits); i++ {
				if i == 0 || hits[i].Record.Weight > hits[best].Record.Weight {
					best = i
				}
			}
			if best >= from && len(hits) > from {
				key = textfold.Words(hits[best].Record.Title)
				catalog.Rank(hits, key)
			}
		}
	}

	// The words may have found an artist by another name, or too few of their
	// songs. Their own work is a short read by identity.
	if len(hits) > 0 && hits[0].Entry.Kind == catalog.Artist && hits[0].Fits(key) && len(kinds) > 1 {
		lanes = lanes[:0]
		for _, k := range kinds[1:] {
			lanes = append(lanes, lane{`"` + artistToken(prefix(k), hits[0].Entry.MBID) + `"`, shortlist})
		}
		if _, err := read(nil, lanes...); err != nil {
			return nil, err
		}
		catalog.Rank(hits, key)
	}

	// A known row settles a search. One that nobody knows may only share the
	// words: "beonce" is also a song by Dave Toon.
	fit, err := s.reach(ctx, hits, asked, len(kinds) > 1)
	if err != nil || fit >= known {
		return hits, err
	}
	// So does a correction that led to a known artist. A guess has to be better
	// known than any other correction, and clearly better than any real match.
	than := 2 * fit
	if key != asked {
		for _, h := range hits {
			than = max(than, h.Record.Weight)
		}
		if than >= known && hits[0].Entry.Kind == catalog.Artist {
			return hits, nil
		}
	}
	// If somebody is called exactly that, they're probably who was meant. It
	// isn't a name and a title, and only a famous name may follow theirs.
	titles := len(kinds) > 1
	if slices.ContainsFunc(hits, func(h catalog.Hit) bool { return h.Entry.Kind == catalog.Artist && whole(h.Record, asked) }) {
		titles, than = false, max(than, famous-1)
	}
	if titles {
		found, err := s.byName(ctx, asked)
		if err != nil {
			return nil, err
		}
		if len(found) > 0 {
			// Nothing moves ahead of a title that has all the words, however
			// rare that is.
			last := len(hits)
			for last > 0 && !whole(hits[last-1].Record, asked) {
				last--
			}
			rest := join(found, hits[last:])
			catalog.Rank(rest, asked)
			hits, real = join(hits[:last:last], rest), real+len(found)
			if fit, err = s.reach(ctx, hits, asked, true); err != nil || fit >= known {
				return hits, err
			}
			than = max(than, 2*fit)
		}
	}
	guessed, err := s.guess(ctx, asked, titles, than)
	if err != nil {
		return nil, err
	}
	if real > 0 {
		return join(hits, guessed), nil
	}
	return join(guessed, hits), nil
}

// reach is how widely the best of the rows that fit the words is issued. An
// artist is as well known as their own work, or for having that exact name on
// many credits, as a composer may.
func (s *Selections) reach(ctx context.Context, hits []catalog.Hit, key string, works bool) (int, error) {
	best, artists := 0, []string{}
	for _, h := range hits {
		if h.Entry.Kind == catalog.Artist {
			if h.Fits(key) {
				if h.Record.Weight >= famous && whole(h.Record, key) {
					return known, nil
				}
				artists = append(artists, h.Record.MBID)
			}
		} else if h.Record.Weight > best && (slices.Contains(artists, first(h.Record)) || h.Fits(key)) {
			if best = h.Record.Weight; best >= known {
				return best, nil
			}
		}
	}
	if works || len(artists) == 0 {
		return best, nil
	}
	// The Artists tab has no works in its list, and has to agree with the rest.
	var theirs []string
	for _, id := range artists[:min(len(artists), 8)] {
		theirs = append(theirs, scope(catalog.Song, id))
	}
	songs, err := s.index.lanes(ctx, s.ids, lane{strings.Join(theirs, " OR "), 8})
	for _, h := range songs {
		if slices.Contains(artists, first(h.Record)) {
			best = max(best, h.Record.Weight)
		}
	}
	return best, err
}

// first is the artist whose work it is. Anyone after them may be a guest.
func first(r catalog.Record) string {
	if len(r.ArtistMBIDs) == 0 {
		return ""
	}
	return r.ArtistMBIDs[0]
}

// whole reports whether a title or an artist's name has all the words.
func whole(r catalog.Record, key string) bool {
	fold := func(name string) string {
		if name = textfold.Words(name); r.Kind == catalog.Artist {
			return strings.TrimPrefix(name, "the ")
		}
		return name
	}
	key = fold(key)
	return slices.ContainsFunc(append([]string{r.Title}, r.Aliases...), func(name string) bool { return fold(name) == key })
}

// join puts the rows that only the second list has after the first.
func join(hits, more []catalog.Hit) []catalog.Hit {
	for _, h := range more {
		if !slices.ContainsFunc(hits, func(old catalog.Hit) bool {
			return old.Record.Kind == h.Record.Kind && old.Record.MBID == h.Record.MBID
		}) {
			hits = append(hits, h)
		}
	}
	return hits
}

// artistTitles searches one artist's titles. Only the credited ID puts a row
// in scope.
func (s *Selections) artistTitles(ctx context.Context, kind, artist, key string) ([]catalog.Hit, error) {
	p, all := prefix(kind), scope(kind, artist)
	lanes := []lane{{all, maxResults}, {all + ` AND "` + titleToken(p, key) + `"`, 64}}
	if q := match(p, key, false); q != "" {
		lanes = append(lanes, lane{all + " AND (" + q + ")", maxResults})
	}
	hits, err := s.index.lanes(ctx, s.ids, lanes...)
	hits = slices.DeleteFunc(hits, func(h catalog.Hit) bool { return !titled(h.Record, artist, key) })
	catalog.Rank(hits, key)
	return hits, err
}
