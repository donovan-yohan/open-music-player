package metadataindex

import (
	"cmp"
	"context"
	"slices"
	"strings"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/textfold"
)

// How widely a work must be issued to be more than a one-off, and for its
// artist to be a likely slip for somebody else's real name. An artist with that
// many credits is known too.
const (
	known  = 3
	famous = 20
)

// A reading is one way to understand a search: an artist's name, their ID once
// it's found, and a title of theirs.
type reading struct{ name, artist, title string }

// readings has the artist first or last. Few names have more than four words.
func readings(key string) []reading {
	words := strings.Fields(textfold.Words(key))
	var out []reading
	for n := 1; n <= 4 && n < len(words); n++ {
		rest := len(words) - n
		out = append(out, reading{name: strings.Join(words[:n], " "), title: strings.Join(words[n:], " ")},
			reading{name: strings.Join(words[rest:], " "), title: strings.Join(words[:rest], " ")})
	}
	return out
}

func scope(kind, artist string) string { return `"` + artistToken(prefix(kind), artist) + `"` }

// titled reports whether the artist is credited and the words begin a title,
// or a word in it. A word in the credit is not a word in the title.
func titled(r catalog.Record, artist, key string) bool {
	return slices.Contains(r.ArtistMBIDs, artist) &&
		slices.ContainsFunc(append(r.Aliases[:len(r.Aliases):len(r.Aliases)], r.Title), func(title string) bool {
			return strings.Contains(" "+textfold.Words(title), " "+key) || textfold.Fold(title) == key
		})
}

func byWeight(hits []catalog.Hit) {
	slices.SortFunc(hits, func(a, b catalog.Hit) int {
		return cmp.Or(cmp.Compare(b.Record.Weight, a.Record.Weight), cmp.Compare(a.Record.MBID, b.Record.MBID))
	})
}

// byName finds an artist called exactly what was typed, and then the title
// among their own. A title has the words of its credit, but not the artist's
// other names, so nothing else finds "아이유 밤편지".
func (s *Selections) byName(ctx context.Context, key string) ([]catalog.Hit, error) {
	ways := readings(key)
	p := prefix(catalog.Artist)
	var lanes []lane
	for _, way := range ways {
		lanes = append(lanes, lane{`"` + titleToken(p, way.name) + `"`, 8}, lane{match(p, way.name, false), 32})
	}
	artists, err := s.index.lanes(ctx, s.ids, lanes...)
	if err != nil {
		return nil, err
	}
	byWeight(artists)
	var theirs []reading
	for _, a := range artists {
		for _, name := range append([]string{a.Record.Title}, a.Record.Aliases...) {
			name = textfold.Words(name)
			for _, way := range ways {
				if way.artist = a.Record.MBID; way.name == name && !slices.Contains(theirs, way) {
					theirs = append(theirs, way)
				}
			}
		}
	}
	theirs, lanes = theirs[:min(len(theirs), 8)], lanes[:0]
	for _, way := range theirs {
		for _, k := range []string{catalog.Album, catalog.Song} {
			// Their best-attested work, where a title can be unfinished, and an
			// exact title in the rest. Common words would read far more rows.
			all := scope(k, way.artist)
			lanes = append(lanes, lane{all, shortlist}, lane{all + ` AND "` + titleToken(prefix(k), way.title) + `"`, 64})
		}
	}
	found, err := s.index.lanes(ctx, s.ids, lanes...)
	var hits []catalog.Hit
	for _, h := range found {
		if i := slices.IndexFunc(theirs, func(way reading) bool { return titled(h.Record, way.artist, way.title) }); i >= 0 {
			h.Credit = theirs[i].name
			hits = append(hits, h)
		}
	}
	return hits, err
}

// guess looks for a well-known artist whose name is one letter away from what
// was typed, alone or with a title that is exactly theirs. It finds nothing
// unless one name is clearly ahead of the others, and of the best row so far.
func (s *Selections) guess(ctx context.Context, key string, titles bool, than int) ([]catalog.Hit, error) {
	words := strings.Fields(textfold.Words(key))
	if len(words) == 0 {
		return nil, nil
	}

	// The whole search is a name. An artist's best song says how well known
	// they are. By their number of credits, session players beat famous bands.
	lanes := misspelled(words)
	if len(words) == 1 {
		lanes = misspelledName(words[0])
	}
	artists, err := s.index.lanes(ctx, s.ids, lanes...)
	if err != nil {
		return nil, err
	}
	byWeight(artists)
	names := foldNames(artists)
	ways := nearest(names, reading{name: strings.Join(words, " ")})
	ways, lanes = ways[:min(len(ways), 8)], lanes[:0]
	for _, way := range ways {
		lanes = append(lanes, lane{scope(catalog.Song, way.artist), 8})
	}
	found, err := s.index.lanes(ctx, s.ids, lanes...)
	if err != nil {
		return nil, err
	}
	// Small acts are often called what a well-known song is called, so a name
	// alone takes a little more than a name with a title.
	if best, ok := clearest(found, ways, max(than, 4)); ok {
		found, err = s.index.lanes(ctx, s.ids, lane{scope(catalog.Album, best.artist), shortlist}, lane{scope(catalog.Song, best.artist), shortlist})
		if err != nil {
			return nil, err
		}
		artist := artists[slices.IndexFunc(artists, func(a catalog.Hit) bool { return a.Record.MBID == best.artist })]
		return guessed(append(found, artist), artist.Record.Title), nil
	}
	if !titles || len(words) == 1 {
		return nil, nil
	}

	// A name and a title, in either order.
	last := slices.Clone(words[1:])
	slices.Reverse(last)
	artists, err = s.index.lanes(ctx, s.ids, slices.Concat(misspelled(last), misspelledName(words[0]), misspelledName(last[0]))...)
	if err != nil {
		return nil, err
	}
	names = append(names, foldNames(artists)...)
	ways, lanes = nil, lanes[:0]
	for _, way := range readings(key) {
		near := nearest(names, way)
		ways = append(ways, near...)
		for _, k := range []string{catalog.Album, catalog.Song} {
			var theirs []string
			for _, way := range near {
				theirs = append(theirs, scope(k, way.artist))
			}
			if len(theirs) > 0 {
				lanes = append(lanes, lane{`"` + titleToken(prefix(k), way.title) + `" AND (` + strings.Join(theirs, " OR ") + `)`, 64})
			}
		}
	}
	found, err = s.index.lanes(ctx, s.ids, lanes...)
	if err != nil {
		return nil, err
	}
	best, ok := clearest(found, ways, than)
	if !ok {
		return nil, nil
	}
	var hits []catalog.Hit
	for _, h := range found {
		if best.has(h.Record) {
			h.Credit = best.name
			hits = append(hits, h)
		}
	}
	return guessed(hits, best.name+" "+best.title), nil
}

// guessed ranks by the corrected words.
func guessed(hits []catalog.Hit, key string) []catalog.Hit {
	for i := range hits {
		hits[i].Guess = true
	}
	catalog.Rank(hits, textfold.Words(key))
	return hits
}

// has reports whether this is the title, or if there is none, work of their
// own. A guest credit on somebody else's song makes nobody known.
func (way reading) has(r catalog.Record) bool {
	if way.title == "" {
		return first(r) == way.artist
	}
	return slices.Contains(r.ArtistMBIDs, way.artist) && textfold.Words(r.Title) == way.title
}

// clearest picks the artist whose work is issued most widely, and at least
// twice as widely as that of anybody with another name.
func clearest(found []catalog.Hit, ways []reading, than int) (best reading, ok bool) {
	most, next := 0, 0
	for _, way := range ways {
		reach := 0
		for _, h := range found {
			if h.Record.Weight > reach && way.has(h.Record) {
				reach = h.Record.Weight
			}
		}
		switch {
		case reach > most:
			if way.name != best.name {
				next = most
			}
			best, most = way, reach
		case way.name != best.name:
			next = max(next, reach)
		}
	}
	return best, most >= known && most > than && most >= 2*next
}

// named is an artist's own name, then their others, folded.
type named struct {
	artist string
	names  []string
}

func foldNames(artists []catalog.Hit) []named {
	var out []named
	for _, a := range artists {
		n := named{artist: a.Record.MBID}
		for _, name := range append([]string{a.Record.Title}, a.Record.Aliases...) {
			n.names = append(n.names, strings.TrimPrefix(textfold.Words(name), "the "))
		}
		out = append(out, n)
	}
	return out
}

// nearest lists the artists whose name is one slip away from the one typed.
// Their other names count only if nobody's own name is: those are often short,
// or belong to somebody in the band.
func nearest(artists []named, typed reading) []reading {
	var own, other []reading
	name := strings.TrimPrefix(typed.name, "the ")
	for _, a := range artists {
		if i := slices.IndexFunc(a.names, func(n string) bool { return slipped(name, n) }); i >= 0 {
			near := reading{name: a.names[i], artist: a.artist, title: typed.title}
			if i == 0 {
				own = append(own, near)
			} else {
				other = append(other, near)
			}
		}
	}
	if len(own) > 0 {
		return own
	}
	return other
}

// guessable words are long enough that one letter rarely makes another word.
func guessable(word string) bool {
	return len(word) >= 4 && len(word) <= 16 && !strings.ContainsFunc(word, func(r rune) bool { return r < 'a' || r > 'z' })
}

// slipped reports whether the names differ by one letter of one word.
func slipped(typed, name string) bool {
	a, b := typed, name
	for a != "" && b != "" && a[0] == b[0] {
		a, b = a[1:], b[1:]
	}
	for a != "" && b != "" && a[len(a)-1] == b[len(b)-1] {
		a, b = a[:len(a)-1], b[:len(b)-1]
	}
	if len(a)+len(b) != 1 && (len(a) != 1 || len(b) != 1) && (len(a) != 2 || len(b) != 2 || a[0] != b[1] || a[1] != b[0]) {
		return false
	}
	words, others := strings.Fields(typed), strings.Fields(name)
	return len(words) == len(others) && !slices.ContainsFunc(words, func(w string) bool { return !guessable(w) && !slices.Contains(others, w) })
}

// edits has every word that is one letter away.
func edits(word string) []string {
	var out []string
	for i := range len(word) + 1 {
		head, tail := word[:i], word[i:]
		for c := 'a'; c <= 'z'; c++ {
			out = append(out, head+string(c)+tail)
			if tail != "" && rune(tail[0]) != c {
				out = append(out, head+string(c)+tail[1:])
			}
		}
		if tail != "" {
			out = append(out, head+tail[1:])
		}
		if len(tail) > 1 && tail[0] != tail[1] {
			out = append(out, head+tail[1:2]+tail[:1]+tail[2:])
		}
	}
	slices.Sort(out)
	return slices.Compact(out)
}

// misspelled finds artists by the first words of a search, with one of them
// changed. The next word narrows a changed first one, so that one read serves
// every longer name.
func misspelled(words []string) []lane {
	if len(words) < 2 {
		return nil
	}
	var lanes []lane
	for i, word := range words[:min(len(words), 4)] {
		if !guessable(word) {
			continue
		}
		rest := words[:i]
		if i == 0 {
			rest = words[1:2]
		}
		q := changed(word)
		for _, same := range rest {
			q = `"` + prefix(catalog.Artist) + "w" + same + `" AND ` + q
		}
		lanes = append(lanes, lane{q, 64})
	}
	return lanes
}

// misspelledName finds an artist by a single word. Many names have that word
// among others, so it takes more rows to find the one that is only that.
func misspelledName(word string) []lane {
	if !guessable(word) {
		return nil
	}
	return []lane{{changed(word), shortlist}}
}

// changed matches every artist's word that is one letter away.
func changed(word string) string {
	var near []string
	for _, w := range edits(word) {
		near = append(near, `"`+prefix(catalog.Artist)+"w"+w+`"`)
	}
	return "(" + strings.Join(near, " OR ") + ")"
}
