package metadataindex

import (
	"cmp"
	"context"
	"slices"
	"strings"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/textfold"
)

// known is how widely a work must be issued to be more than a one-off.
const known = 3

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
