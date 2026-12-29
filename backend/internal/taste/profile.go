// Package taste models an imported preference, not a play, vote, or Library copy.
package taste

import (
	"cmp"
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
	Songs         []Song
	OnlineArtists []string
}

type Summary struct {
	Revision          string `json:"revision"`
	SongCount         int    `json:"songCount"`
	ArtistCount       int    `json:"artistCount"`
	OnlineArtistCount int    `json:"onlineArtistCount"`
	Samples           []Song `json:"samples"`
	CanMatch          bool   `json:"canMatch"`
}

// Don't fold away version punctuation or accents. This key is useful for taste,
// never evidence of an edition, playback permission, or recording ownership.
func Key(s string) string {
	return strings.ToLower(norm.NFC.String(strings.Join(strings.Fields(s), " ")))
}

func validText(s string, limit int) bool {
	return len(s) > 0 && len(s) <= limit && s == strings.TrimSpace(s) && !strings.Contains(s, "://") &&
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
	Sample   Song
	Strength int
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
			i.Artists = append(i.Artists, Artist{})
		}
		a := &i.Artists[pos]
		a.Strength += song.Weight
		if song.Weight > a.Sample.Weight {
			a.Sample = song
		}
	}
	for n := range i.Artists {
		a := &i.Artists[n]
		a.Strength = a.Sample.Weight + min(35, (a.Strength-a.Sample.Weight)/4)
	}
	slices.SortFunc(i.Artists, func(a, b Artist) int {
		return cmp.Or(cmp.Compare(b.Strength, a.Strength), strings.Compare(a.Sample.Artist, b.Sample.Artist))
	})
	for n, a := range i.Artists {
		i.byName[Key(a.Sample.Artist)] = n
	}
	return i
}

func (i Index) Known(artist, title string) bool {
	return i.known[[2]string{Key(artist), Key(title)}] > 0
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
	artists := p.Index().Artists
	s := Summary{Revision: p.Revision, SongCount: len(p.Songs), ArtistCount: len(artists), OnlineArtistCount: len(p.OnlineArtists), Samples: []Song{}}
	for _, a := range artists[:min(MaxLookups, len(artists))] {
		s.Samples = append(s.Samples, a.Sample)
	}
	return s
}
