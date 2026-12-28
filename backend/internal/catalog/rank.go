package catalog

import (
	"cmp"
	"slices"
	"strings"
	"unicode/utf8"

	"github.com/openmusicplayer/backend/internal/romaji"
	"github.com/openmusicplayer/backend/internal/textfold"
)

// A Phrase can use a selective part of the full expression as its index
// condition. Terms always tests the complete phrase, including short words.
type Phrase struct {
	Key, Terms, Anchor string
}

// Query separates navigation (by exact credited ID) from lexical searches.
// Words and romaji.Query emit no user-supplied tsquery operators.
func (s Search) Query() (Phrase, error) {
	if s.Limit < 1 || s.Limit > 50 || s.Offset < 0 || s.Offset > 200 || !utf8.ValidString(s.Text) || utf8.RuneCountInString(s.Text) > 160 || !validText(s.Text) ||
		(s.ArtistMBID != "" && (!ValidID(s.ArtistMBID) || s.AlbumMBID != "")) || (s.AlbumMBID != "" && !ValidID(s.AlbumMBID)) {
		return Phrase{}, ErrInvalid
	}
	switch s.Kind {
	case "", "all", Artist, Album, Song:
	default:
		return Phrase{}, ErrInvalid
	}
	if s.Releases {
		if s.Kind != "" || s.Text != "" || s.ArtistMBID != "" || s.AlbumMBID != "" {
			return Phrase{}, ErrInvalid
		}
		return Phrase{}, nil
	}
	if s.Text == "" {
		if s.ArtistMBID != "" || s.AlbumMBID != "" {
			return Phrase{}, nil
		}
		return Phrase{}, ErrInvalid
	}
	key := textfold.Words(s.Text)
	if key == "" {
		return Phrase{Key: textfold.Fold(s.Text)}, nil
	}
	words := strings.Fields(key)
	var anchors []string
	for i, w := range words {
		size := utf8.RuneCountInString(w)
		words[i] = "'" + w + "'"
		if size >= 3 || i == len(words)-1 {
			words[i] += ":*"
		}
		if size >= 4 {
			anchors = append(anchors, words[i])
		}
	}
	q := Phrase{Key: key, Terms: strings.Join(words, " & ")}
	if len(anchors) > 0 && len(anchors) < len(words) {
		q.Anchor = strings.Join(anchors, " & ")
	}
	// Prefix the kana-only namespace, so loose spellings cannot collide with
	// English tokens. Both branches must admit the same alternate readings.
	if loose := romaji.Query(key, ""); loose != "" {
		loose = strings.ReplaceAll(" "+loose, " '", " '~")
		loose = strings.ReplaceAll(loose, "('", "('~")
		q.Terms = "(" + q.Terms + ") | (" + loose + ")"
		if q.Anchor != "" {
			q.Anchor = "(" + q.Anchor + ") | (" + loose + ")"
		}
	}
	return q, nil
}

// NearTitles enumerates one extra key or one adjacent swap. An exact title
// lookup remains available for the long tail, without a catalog-wide fuzzy scan.
func (q Phrase) NearTitles() []string {
	rs := []rune(q.Key)
	if len(rs) < 4 || len(rs) > 160 || q.Terms == "" {
		return nil
	}
	out := make([]string, 0, 2*len(rs))
	for i, r := range rs {
		if i == 0 || r != rs[i-1] {
			out = append(out, string(rs[:i])+string(rs[i+1:]))
		}
		if i+1 < len(rs) && r != rs[i+1] {
			rs[i], rs[i+1] = rs[i+1], rs[i]
			out = append(out, string(rs))
			rs[i], rs[i+1] = rs[i+1], rs[i]
		}
	}
	return out
}

type Hit struct {
	Record Record
	Entry  Entry
}

type relevance struct {
	field, edition, established, artist, owned, weight, song, length int
	id                                                               string
}

// A typed prefix may straddle the credit and title in either order. Match
// the beginning of the title, not a medley or the text of a version note.
func titleCredit(title, artist, q string) int {
	if title == q {
		return 8
	}
	// An artist prefix is not two independent pieces of evidence. In
	// “the wind”, don't count “the” in the title and “wind” in the credit
	// as a stronger match than the whole artist name “The Windows”.
	if title == "" || artist == "" || strings.HasPrefix(artist, q) {
		return 0
	}
	best := 0
	by := " " + artist
	try := func(name, credit string) {
		if !strings.HasPrefix(title, name) || !strings.Contains(by, " "+credit) {
			return
		}
		// One stray initial in a credit shouldn't outrank an artist prefix.
		wholeCredit := strings.Contains(by+" ", " "+credit+" ")
		switch {
		case title == name && wholeCredit:
			best = 8
		case (!wholeCredit && utf8.RuneCountInString(credit) == 1) || (name != title && utf8.RuneCountInString(name) == 1):
			return
		case title == name || wholeCredit:
			best = max(best, 7)
		default:
			best = max(best, 6)
		}
	}
	for i, ch := range q {
		if ch == ' ' {
			try(q[:i], q[i+1:])
			try(q[i+1:], q[:i])
		}
	}
	return best
}

// Incidental words such as 'the' in a credit must not select a live take
// or DJ mix. A venue or date that the user adds is also a version signal.
func editionIntent(q, title, artist, version string) int {
	words := strings.Fields(version)
	for _, word := range strings.Fields(q) {
		if slices.Contains(words, word) && !strings.Contains(" "+title+" "+artist+" ", " "+word+" ") {
			return 1
		}
	}
	// The original recording often has a more precise label than a lone
	// compilation copy. Only neutral descriptors are interchangeable here:
	// "original live version" and "album remix" are still alternatives.
	for _, word := range words {
		switch word {
		case "original", "album", "studio", "version", "mono", "stereo", "explicit", "12", "7", "inch":
		case "mix":
			if len(words) == 1 {
				return -1
			}
		default:
			return -1
		}
	}
	return 0
}

func (h Hit) rank(q string) relevance {
	title := textfold.Words(h.Entry.Title)
	artist := textfold.Words(h.Entry.Artist)
	r := relevance{weight: h.Record.Weight, length: utf8.RuneCountInString(title), id: h.Entry.MBID}
	if h.Entry.TrackID != 0 {
		r.owned = 1
	}
	r.field = titleCredit(title, artist, q)
	if r.field == 0 {
		switch {
		case strings.HasPrefix(title, q):
			r.field = 5
		case strings.Contains(" "+title, " "+q):
			r.field = 4
		case strings.HasPrefix(artist, q):
			r.field = 2
		default:
			r.field = 1
		}
	}
	for _, name := range h.Record.Aliases {
		if r.field == 8 {
			break
		}
		alias := textfold.Words(name)
		if alias == q {
			r.field = max(r.field, 7)
		} else if strings.HasPrefix(alias, q) {
			r.field = max(r.field, 4)
		} else {
			// Localized names and shorter official titles can be credited too.
			r.field = max(r.field, titleCredit(alias, artist, q))
		}
	}
	// Artist weights count distinct credits, whereas songs count editions.
	// Prefer artists for comparable matches, not a one-off namesake over
	// a well-attested recording, album or a copy the listener actually kept.
	if r.field == 8 && (r.weight >= 3 || r.owned == 1) {
		r.established = 1
	}
	switch h.Entry.Kind {
	case Artist:
		r.artist = 1
	case Song:
		r.song = 1
		if h.Entry.Version != "" {
			r.edition = editionIntent(q, title, artist, textfold.Words(h.Entry.Version))
		}
	}
	return r
}

func Rank(hits []Hit, key string) {
	scores := make(map[[2]string]relevance, len(hits))
	for _, h := range hits {
		scores[[2]string{h.Entry.Kind, h.Entry.MBID}] = h.rank(key)
	}
	slices.SortStableFunc(hits, func(x, y Hit) int {
		a, b := scores[[2]string{x.Entry.Kind, x.Entry.MBID}], scores[[2]string{y.Entry.Kind, y.Entry.MBID}]
		return cmp.Or(cmp.Compare(b.field, a.field), cmp.Compare(b.edition, a.edition),
			cmp.Compare(b.established, a.established), cmp.Compare(b.artist, a.artist),
			cmp.Compare(b.owned, a.owned), cmp.Compare(b.weight, a.weight),
			cmp.Compare(b.song, a.song), cmp.Compare(a.length, b.length), cmp.Compare(a.id, b.id))
	})
	// When the first two hits are a title track and its own collection,
	// overlapping editions are not independent votes for the song. Lead
	// with the collection unless the track has at least twice its reach,
	// is already saved, or the query picks that recording specifically.
	if len(hits) > 1 && hits[0].Entry.Kind == Song && hits[1].Entry.Kind == Album {
		cut, group := hits[0].Entry, hits[1].Entry
		a, b := scores[[2]string{Song, cut.MBID}], scores[[2]string{Album, group.MBID}]
		if cut.AlbumMBID == group.MBID && cut.Title == group.Title && len(cut.ArtistMBIDs) > 0 &&
			slices.Equal(cut.ArtistMBIDs, group.ArtistMBIDs) && a.field == b.field &&
			a.edition == 0 && a.owned == 0 && a.weight < 2*b.weight {
			hits[0], hits[1] = hits[1], hits[0]
		}
	}
	// If the best result is the exact artist, show a representative song
	// and album by that artist before namesakes and incidental title hits.
	// A shared display name or a guest credit alone is not enough.
	if len(hits) > 1 && hits[0].Entry.Kind == Artist && textfold.Words(hits[0].Entry.Title) == key {
		artist := hits[0].Entry.MBID
		next := 1
		for _, kind := range []string{Song, Album} {
			best := -1
			var top relevance
			for i := next; i < len(hits); i++ {
				e := hits[i].Entry
				if e.Kind != kind || len(e.ArtistMBIDs) == 0 || e.ArtistMBIDs[0] != artist {
					continue
				}
				r := scores[[2]string{kind, e.MBID}]
				if best == -1 || cmp.Or(cmp.Compare(r.edition, top.edition), cmp.Compare(r.owned, top.owned), cmp.Compare(r.weight, top.weight)) > 0 {
					best, top = i, r
				}
			}
			if best >= 0 {
				h := hits[best]
				copy(hits[next+1:best+1], hits[next:best])
				hits[next] = h
				next++
			}
		}
	}
}
