// Package taste models an imported preference, not a play, vote, or Library copy.
package taste

import (
	"cmp"
	"regexp"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"

	"golang.org/x/text/unicode/norm"
)

const (
	MaxSongs    = 2048
	MaxLookups  = 3
	NoRevision  = "none"
	DailySource = "taste-musicbrainz-v1"
)

type Song struct {
	Artist string `json:"artist"`
	Title  string `json:"title"`
	Weight int    `json:"weight"`
}

type Profile struct {
	Revision      string
	Imports       Imports
	Songs         []Song
	OnlineArtists []string
	active        []Song          // before adding passive Library saves, for legacy callers
	library       map[string]Song // strongest current Library sample per credit
}

// WithListening builds the local projection without altering reviewed imports.
func (p Profile) WithListening(engaged, saved []Song) Profile {
	if len(engaged)+len(saved) == 0 {
		return p
	}
	p.library = make(map[string]Song)
	for _, songs := range [][]Song{engaged, saved} {
		for _, s := range songs {
			name := Key(s.Artist)
			if prev, ok := p.library[name]; !ok || CompareSongs(s, prev) < 0 {
				p.library[name] = s
			}
		}
	}
	p.active = MergeSongs(p.Songs, engaged)
	p.Songs = MergeSongs(p.active, saved)
	return p
}

// ActiveIndex preserves the legacy starter and seeded radio inputs.
func (p Profile) ActiveIndex() Index {
	if p.library != nil {
		return Profile{Songs: p.active}.Index()
	}
	return p.Index()
}

type Summary struct {
	SelectionSummary
	Revision          string `json:"revision"`
	OnlineArtistCount int    `json:"onlineArtistCount"`
	CanMatch          bool   `json:"canMatch"`
}

// Don't fold away version punctuation or accents. This key is useful for taste,
// never evidence of an edition, playback permission, or recording ownership.
func Key(s string) string {
	return strings.ToLower(norm.NFC.String(strings.Join(strings.Fields(s), " ")))
}

// A Spotify link stands in for a missing name. "Spotify: Live Session" is a title.
var spotifyURI = regexp.MustCompile(`(?i)\bspotify:[a-z]+:\S`)

func validText(s string, limit int) bool {
	return len(s) > 0 && len(s) <= limit && s == strings.TrimSpace(s) && !strings.Contains(s, "://") &&
		!spotifyURI.MatchString(s) &&
		!strings.ContainsFunc(s, func(r rune) bool { return unicode.IsControl(r) || r == utf8.RuneError })
}

func (s Song) Valid() bool {
	if !validText(s.Artist, 160) || !validText(s.Title, 240) || s.Weight < 1 || s.Weight > 100 {
		return false
	}
	switch Key(s.Artist) {
	case "", "unknown", "unknown artist", "[unknown]", "various artists":
		return false
	}
	return true
}

// An artist's strongest track sets a floor. Additional songs help, but a
// 100-song compilation cannot drown out a frequently played single.
type Artist struct {
	Sample      Song
	Strength    int
	FromLibrary bool
	LoneSave    bool // only one saved title, without a play, favorite or import
}

type Index struct {
	Artists []Artist
	byName  map[string]int
	known   map[[2]string]int
}

func (p Profile) Index() Index {
	i := Index{byName: make(map[string]int), known: make(map[[2]string]int, len(p.Songs))}
	for _, song := range p.Songs {
		name := Key(song.Artist)
		i.known[[2]string{name, Key(song.Title)}] = song.Weight
		pos, exists := i.byName[name]
		if !exists {
			pos = len(i.Artists)
			i.byName[name] = pos
			_, local := p.library[name]
			i.Artists = append(i.Artists, Artist{FromLibrary: local, LoneSave: local})
		} else {
			i.Artists[pos].LoneSave = false
		}
		a := &i.Artists[pos]
		a.Strength += song.Weight
		if song.Weight > a.Sample.Weight {
			a.Sample = song
		}
	}
	for _, s := range p.active {
		i.Artists[i.byName[Key(s.Artist)]].LoneSave = false
	}
	for n := range i.Artists {
		a := &i.Artists[n]
		a.Strength = a.Sample.Weight + min(35, (a.Strength-a.Sample.Weight)/4)
		// Imports can reinforce the artist but cannot replace the one
		// representative title used for exact catalog resolution.
		if a.FromLibrary {
			a.Sample = p.library[Key(a.Sample.Artist)]
		}
	}
	slices.SortFunc(i.Artists, func(a, b Artist) int {
		return cmp.Or(cmp.Compare(b.Strength, a.Strength), strings.Compare(a.Sample.Artist, b.Sample.Artist))
	})
	// Catalog and metadata lookups read bounded prefixes. Start with the
	// Library and alternate with import-only artists so neither source can
	// exhaust that budget. Keep strength order within each source and leave
	// final affinity scores (and import-only summaries) untouched.
	if len(p.library) > 0 {
		var local, supplemental []Artist
		for _, a := range i.Artists {
			if a.FromLibrary {
				local = append(local, a)
			} else {
				supplemental = append(supplemental, a)
			}
		}
		i.Artists = i.Artists[:0]
		for len(local) > 0 && len(supplemental) > 0 {
			i.Artists = append(i.Artists, local[0], supplemental[0])
			local, supplemental = local[1:], supplemental[1:]
		}
		i.Artists = append(i.Artists, local...)
		i.Artists = append(i.Artists, supplemental...)
	}
	for n, a := range i.Artists {
		i.byName[Key(a.Sample.Artist)] = n
	}
	return i
}

func (i Index) LibraryArtist(artist string) bool {
	n, ok := i.byName[Key(artist)]
	return ok && i.Artists[n].FromLibrary
}

func (i Index) Known(artist, title string) bool {
	return i.known[[2]string{Key(artist), Key(title)}] > 0
}

// A lone save can introduce another song but cannot recommend itself.
func (i Index) IsLoneSave(artist, title string) bool {
	return i.Known(artist, title) && i.Artists[i.byName[Key(artist)]].LoneSave
}

func (i Index) Affinity(artist, title string) int {
	name := Key(artist)
	n, ok := i.byName[name]
	if !ok {
		return 0
	}
	// Zero is reserved for an unrelated artist, even at the minimum weight.
	return max(1, min(100, i.Artists[n].Strength/2+i.known[[2]string{name, Key(title)}]/2))
}

func (p Profile) Summary() Summary {
	return Summary{SelectionSummary: summarize(p.Songs), Revision: p.Revision, OnlineArtistCount: len(p.OnlineArtists)}
}
