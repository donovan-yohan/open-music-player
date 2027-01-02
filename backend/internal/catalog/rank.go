package catalog

import (
	"cmp"
	"slices"
	"strings"
	"unicode"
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
	if s.Limit < 1 || s.Limit > 50 || s.Offset < 0 || s.Offset > MaxOffset || !utf8.ValidString(s.Text) || utf8.RuneCountInString(s.Text) > 160 || !validText(s.Text) ||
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
	// Credit is the artist's other name, if the listener typed that one:
	// "아이유" finds songs that are credited only to IU.
	Credit string
	Guess  bool // found by a name like the one typed, so never a strong match
}

type relevance struct {
	group                                                            int // within the work of an exact artist; see Rank
	field, edition, established, artist, owned, weight, song, length int
	id                                                               string
	titled, part                                                     bool // all the words are in the title, or in it and only part of the credit
}

// A typed prefix may straddle the credit and title in either order. Match
// the beginning of the title, not a medley or the text of a version note.
func titleCredit(title, artist, q string) int {
	if title == q {
		return 8
	}
	// An artist prefix is not two independent pieces of evidence. In
	// “the wind”, don't count “the” in the title and “wind” in the credit
	// as a stronger match than the whole artist name “The Windows”. Nor does
	// a title that begins with all of the words need help from its credit.
	if title == "" || artist == "" || strings.HasPrefix(artist, q) || strings.HasPrefix(title, q) {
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
		case credit == "the" || name == "the" && name != title:
			return
		case !wholeCredit && len(credit) == 2 && !strings.HasPrefix(artist, credit):
			return // “pop off po” isn't “Pop Off” by somebody's Ping Pong band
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

// inPart reports whether the words beside the title are only some of the credit.
func inPart(title, artist, q string) bool {
	for _, credit := range []string{artist, strings.TrimPrefix(artist, "the ")} {
		if q == title+" "+credit || q == credit+" "+title {
			return false
		}
	}
	return title != q
}

// Incidental words such as 'the' in a credit must not select a live take
// or DJ mix. A venue or date that the user adds is also a version signal.
// Nor does a word of the title itself: notes often repeat the song's other
// name, as in "Hallelujah - Hebrew version". Names holds the aliases typed.
func editionIntent(q, title, artist, names, version string) int {
	words := strings.Fields(version)
	for _, word := range strings.Fields(q) {
		if slices.Contains(words, word) && !strings.Contains(" "+title+" "+artist+" "+names+" ", " "+word+" ") {
			return 1
		}
	}
	// The original recording often has a more precise label than a lone
	// compilation copy, and labels such as "English version" or a quoted
	// lyric only tell namesakes apart. Step back for words that name another
	// performance or edit, not for every note that isn't on a known list.
	other := false
	for _, word := range words {
		switch word {
		case "live", "remix", "remixed", "rmx", "demo", "demos", "acoustic", "unplugged", "instrumental", "karaoke",
			"acapella", "cappella", "dub", "edit", "clean", "re", "rerecorded", "rehearsal", "session", "sessions",
			"take", "outtake", "bootleg", "medley", "mashup", "cover", "commentary", "fake", "dj", "reprise", "alternate", "alternative":
			return -1
		case "original", "album", "studio", "version", "mono", "stereo", "explicit", "12", "7", "inch", "mix":
		default:
			other = true
		}
	}
	// "original stereo mix" is the song; "mix" alone or "club mix" is not.
	if slices.Contains(words, "mix") && (other || len(words) == 1) {
		return -1
	}
	return 0
}

func latin(s string) bool {
	return !strings.ContainsFunc(s, func(r rune) bool { return unicode.IsLetter(r) && !unicode.Is(unicode.Latin, r) })
}

// Names made only of punctuation ("!!!") have no words to compare.
func foldTitle(s string) string {
	if words := textfold.Words(s); words != "" {
		return words
	}
	return textfold.Fold(s)
}

func (h Hit) rank(q string) relevance {
	title := foldTitle(h.Entry.Title)
	artist := textfold.Words(cmp.Or(h.Credit, h.Entry.Artist))
	if h.Entry.Kind == Artist && !strings.HasPrefix(q, "the ") {
		title = strings.TrimPrefix(title, "the ") // “beatles”
	}
	if initials := strings.ReplaceAll(title, " ", ""); len(title) > 1 && len(title) == 2*len(initials)-1 && initials == q {
		title = q // “Y.M.C.A.”
	}
	r := relevance{weight: h.Record.Weight, length: utf8.RuneCountInString(title), titled: title == q, id: h.Entry.MBID}
	if h.Entry.TrackID != 0 {
		r.owned = 1
	}
	r.field = titleCredit(title, artist, q)
	r.part = r.field == 8 && inPart(title, artist, q)
	if r.field == 0 {
		switch {
		case title == "the "+q:
			r.field = 7 // “sound of silence”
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
	names := ""
	for _, name := range h.Record.Aliases {
		if r.field == 8 {
			break
		}
		alias := textfold.Words(name)
		if strings.HasPrefix(alias, q) || titleCredit(alias, artist, q) > 0 {
			names += " " + alias
		}
		if alias == q && h.Entry.Kind != Artist && latin(title) != latin(q) {
			// Nobody types 紅蓮華 on a Latin keyboard, so reach decides
			// between it and a cover spelled “Gurenge”. In one script an
			// alias is often just a variant: “Angel” isn't “Angels”.
			r.field, r.part, r.titled = 8, false, true
		} else if alias == q {
			r.field = max(r.field, 7)
		} else if strings.HasPrefix(alias, q) {
			r.field = max(r.field, 4)
		} else {
			// Localized names and shorter official titles can be credited too.
			if field := titleCredit(alias, artist, q); field > r.field {
				r.field, r.part = field, field == 8 && inPart(alias, artist, q)
			}
		}
	}
	// Artist weights count distinct credits, whereas songs count editions.
	// Prefer artists for comparable matches, not a one-off namesake over
	// a well-attested recording, album or a copy the listener actually kept.
	if r.field >= 7 {
		if r.weight >= 3 || r.owned == 1 {
			r.established = 1
		} else {
			// A one-off of that exact name doesn't beat a well-known work
			// whose translated or romanized title it is.
			r.field, r.part = 7, false
		}
	}
	switch h.Entry.Kind {
	case Artist:
		// A word in the note that tells two artists apart ("pop/punk group")
		// is not a name. It can't put an artist ahead of songs.
		if r.field > 1 {
			r.artist = 1
		}
	case Song:
		r.song = 1
		if h.Entry.Version != "" {
			r.edition = editionIntent(q, title, artist, names, textfold.Words(h.Entry.Version))
		}
	}
	return r
}

// Answers reports whether the words name this row in full: its title or an
// alias, or its title together with its credit. A one-off release may share
// the start of a name that's still being typed, so it doesn't settle a search.
func (h Hit) Answers(key string) bool { return h.rank(key).established == 1 }

// Starts reports whether the title or the title and credit begin that way.
func (h Hit) Starts(key string) bool { return h.rank(key).field >= 5 }

// Fits reports whether the words begin, or appear together in, the title, or
// name the title and the credit, or the artist.
func (h Hit) Fits(key string) bool { return !h.Guess && h.rank(key).field >= 2 }

func (h Hit) id() [2]string { return [2]string{h.Entry.Kind, h.Entry.MBID} }

// The first credit owns the work. A guest or remixer credit is not enough.
func (h Hit) by(artist Hit) bool {
	return len(h.Entry.ArtistMBIDs) > 0 && h.Entry.ArtistMBIDs[0] == artist.Entry.MBID
}

func Rank(hits []Hit, key string) {
	scores := make(map[[2]string]relevance, len(hits))
	for _, h := range hits {
		scores[h.id()] = h.rank(key)
	}
	// An artist comes before comparable works of the same name. One whose
	// own work is far less widely issued doesn't: “Creep” is a song before
	// it's a duo. Credits alone undercount bands that never collaborate.
	// While a name is being typed, only a one-off namesake steps back.
	reach := make(map[string]int)
	for _, h := range hits {
		if ids := h.Entry.ArtistMBIDs; h.Entry.Kind != Artist && len(ids) > 0 {
			reach[ids[0]] = max(reach[ids[0]], h.Record.Weight)
		}
	}
	for _, h := range hits {
		r := scores[h.id()]
		if r.artist == 0 || r.field < 7 && r.weight >= 3 {
			continue
		}
		own := max(r.weight, reach[h.Entry.MBID])
		for _, work := range hits {
			w := scores[work.id()]
			if w.artist == 0 && work.Entry.Kind != Artist && min(w.field, 7) >= min(r.field, 7) && w.edition >= 0 && w.weight > 2*own && !work.by(h) {
				r.artist = 0
				scores[h.id()] = r
				break
			}
		}
	}
	// People type a surname, or only the first of several artists, so any words
	// of a credit will do. But if a known title has all the words, that's what
	// they mean: “plastic love” isn't “Love” by John Lennon / Plastic Ono Band.
	titled := false
	for _, r := range scores {
		titled = titled || r.titled && r.established == 1 && r.artist == 0
	}
	for id, r := range scores {
		if titled && r.part {
			r.artist = -1
			scores[id] = r
		}
	}
	order := func(x, y Hit) int {
		a, b := scores[x.id()], scores[y.id()]
		// Any complete match of the right version beats a live take or remix.
		return cmp.Or(cmp.Compare(b.group, a.group), cmp.Compare(min(b.field, 7), min(a.field, 7)), cmp.Compare(b.edition, a.edition),
			cmp.Compare(b.field, a.field), cmp.Compare(b.established, a.established), cmp.Compare(b.artist, a.artist),
			cmp.Compare(b.owned, a.owned), cmp.Compare(b.weight, a.weight),
			cmp.Compare(b.song, a.song), cmp.Compare(a.length, b.length), cmp.Compare(a.id, b.id))
	}
	slices.SortStableFunc(hits, order)
	// When the first two hits are a title track and its own collection,
	// overlapping editions are not independent votes for the song. Lead
	// with the collection unless the track has at least twice its reach,
	// is already saved, or the query picks that recording specifically.
	if len(hits) > 1 && hits[0].Entry.Kind == Song && hits[1].Entry.Kind == Album {
		cut, group := hits[0].Entry, hits[1].Entry
		a, b := scores[hits[0].id()], scores[hits[1].id()]
		if cut.AlbumMBID == group.MBID && cut.Title == group.Title && len(cut.ArtistMBIDs) > 0 &&
			slices.Equal(cut.ArtistMBIDs, group.ArtistMBIDs) && a.field == b.field &&
			a.edition == 0 && a.owned == 0 && a.weight < 2*b.weight {
			hits[0], hits[1] = hits[1], hits[0]
		}
	}
	if len(hits) < 2 {
		return
	}
	lift := func(from, to int) {
		h := hits[from]
		copy(hits[to+1:from+1], hits[to:from])
		hits[to] = h
	}
	leader, top := hits[0], scores[hits[0].id()]
	if leader.Entry.Kind != Artist {
		// Keep the artist of that name in sight behind better known works.
		const shelf = 3
		for i := shelf + 1; i < len(hits); i++ {
			if r := scores[hits[i].id()]; hits[i].Entry.Kind == Artist && r.field == 8 {
				lift(i, shelf)
				break
			}
		}
		return
	}
	// If the best result is the exact artist, show representative songs and
	// albums by that artist, then other artists of that name, the rest of the
	// work and only then other people's titles that contain the name.
	// A shared display name or a guest credit alone is not enough. While the
	// name is still being typed, one song and one album are enough.
	shown := []string{Song, Album}
	switch {
	case top.field >= 7:
		for _, h := range hits[1:] {
			r := scores[h.id()]
			switch {
			case h.by(leader):
				r.group, r.field, r.established = 1, 0, 0 // ordered by version and weight alone
			case h.Entry.Kind == Artist && r.field == 8:
				r.group = 2
			}
			scores[h.id()] = r
		}
		slices.SortStableFunc(hits[1:], order)
		shown = []string{Song, Album, Song, Song, Album, Song, Song, Album, Song, Album}
	case top.field < 4:
		return
	}
	next := 1
	for _, kind := range shown {
		best := -1
		var most relevance
		for i := next; i < len(hits); i++ {
			if hits[i].Entry.Kind != kind || !hits[i].by(leader) {
				continue
			}
			r := scores[hits[i].id()]
			if best == -1 || cmp.Or(cmp.Compare(r.edition, most.edition), cmp.Compare(r.owned, most.owned), cmp.Compare(r.weight, most.weight)) > 0 {
				best, most = i, r
			}
		}
		if best >= 0 {
			lift(best, next)
			next++
		}
	}
}

// How well the leading result answers the words typed.
const (
	Strong = "strong"
	Weak   = "weak"
	None   = "none"
)

// Leading keeps one kind of a ranked pool (or all of them) and grades its
// first row. Strong means the typed words begin, or appear together in, its
// title, or name the title and the credit, or its artist. Words scattered
// over the title, credit and version note, and corrected typos, are weak.
// Guesses come after everything that was found by the words themselves.
func Leading(ranked []Hit, kind, key string) ([]Hit, string) {
	if key == "" && len(ranked) > 0 {
		return ranked, Strong // a list by identity, not a guess from words
	}
	// Compilations can carry a dozen unmerged recordings of one song, all
	// with the same name, credit and note. They may still be different takes,
	// so list the best one in place and the rest last, never drop them.
	// An exact artist's repeats still come before other people's titles.
	own := -1
	if len(ranked) > 0 && ranked[0].Entry.Kind == Artist && ranked[0].rank(key).field >= 7 {
		for i, h := range ranked {
			if h.by(ranked[0]) {
				own = i
			}
		}
	}
	var rows, repeats []Hit
	seen := make(map[string]bool)
	for i, h := range ranked {
		if i == own+1 || i > 0 && h.Guess && !ranked[i-1].Guess {
			rows, repeats = append(rows, repeats...), nil
		}
		if kind != "" && kind != "all" && h.Entry.Kind != kind {
			continue
		}
		if h.Entry.Kind == Song {
			name := strings.Join([]string{foldTitle(h.Entry.Title), strings.Join(h.Entry.ArtistMBIDs, ","), textfold.Words(h.Entry.Version)}, "|")
			if seen[name] {
				repeats = append(repeats, h)
				continue
			}
			seen[name] = true
		}
		rows = append(rows, h)
	}
	if len(rows) == 0 {
		return nil, None
	}
	rows = append(rows, repeats...)
	// "아이유" can find IU, whose songs are credited only as IU.
	leader := ranked[0]
	if rows[0].Fits(key) || leader.Entry.Kind == Artist && rows[0].by(leader) && leader.Fits(key) {
		return rows, Strong
	}
	return rows, Weak
}
