package musicbrainz

import (
	"cmp"
	"slices"
	"strings"
	"time"
	"unicode"
)

// DefaultEdition picks the edition a listener sees first, and the one a song
// is saved from when they never chose. Every client must get the same answer,
// so the choice depends on the editions alone and never on their order, unless
// none of them has a date.
//
// An expanded edition comes after the album itself. Deluxe boxes often carry the
// original's date, or a fuller one. A bonus track or two doesn't count: the
// shorter edition may be the one that lost songs on its way to another country.
func DefaultEdition(editions []DiscoverEdition) (DiscoverEdition, bool) {
	usual, best := usualLength(editions), -1
	expanded := func(e DiscoverEdition) bool {
		usual := cmp.Or(e.Group.UsualLength, usual)
		return usual > 0 && e.ListedTracks != nil && 5**e.ListedTracks >= 6*usual
	}
	for i := range editions {
		if editions[i].DiscCount == 0 {
			continue
		}
		if best < 0 || cmp.Or(
			cmp.Compare(editionClass(editions[i], expanded(editions[i])), editionClass(editions[best], expanded(editions[best]))),
			compareEditions(editions[i], editions[best]),
		) < 0 {
			best = i
		}
	}
	if best < 0 {
		return DiscoverEdition{}, false
	}
	return editions[best], true
}

// usualLength is the number of songs on most official editions. When two are as
// common, it is the one that came out first, or else the smaller. A bare year
// counts as its first day, which keeps one order however the editions come. It
// is 0 when no edition says.
func usualLength(editions []DiscoverEdition) int {
	type length struct {
		songs, editions int
		since           string
	}
	lengths := make(map[int]length)
	for _, e := range editions {
		if e.Status == "Official" && e.DiscCount > 0 && e.ListedTracks != nil && *e.ListedTracks > 0 {
			l := lengths[*e.ListedTracks]
			l.songs = *e.ListedTracks
			l.editions++
			if date := cmp.Or(e.Date, "9999"); l.since == "" || date < l.since {
				l.since = date
			}
			lengths[l.songs] = l
		}
	}
	var usual length
	for _, l := range lengths {
		if usual.songs == 0 || cmp.Or(
			cmp.Compare(usual.editions, l.editions), cmp.Compare(l.since, usual.since), cmp.Compare(l.songs, usual.songs),
		) < 0 {
			usual = l
		}
	}
	return usual.songs
}

// compareEditions prefers an official edition with a full date, then any dated
// one. Simultaneous releases are common: take the uncensored one, then digital
// before physical, then worldwide before one country.
func compareEditions(a, b DiscoverEdition) int {
	if byClass := cmp.Compare(editionClass(a, false), editionClass(b, false)); byClass != 0 {
		return byClass
	}
	if a.Date == "" && b.Date == "" {
		return 0 // first listed
	}
	return cmp.Or(
		cmp.Compare(a.Date, b.Date),
		first(!clean(a), !clean(b)),
		first(slices.Contains(a.Formats, "Digital Media"), slices.Contains(b.Formats, "Digital Media")),
		first(a.Country == "XW", b.Country == "XW"),
		cmp.Compare(a.ReleaseMBID, b.ReleaseMBID),
	)
}

func editionClass(e DiscoverEdition, expanded bool) int {
	_, err := time.Parse(time.DateOnly, e.Date)
	switch official := e.Status == "Official"; {
	case official && !expanded && err == nil:
		return 0
	case official && !expanded && e.Date != "":
		return 1
	case e.Date != "":
		return 2
	default:
		return 3
	}
}

// MusicBrainz tells otherwise equal editions apart as “clean” and “explicit”.
func clean(e DiscoverEdition) bool {
	return slices.Contains(strings.FieldsFunc(strings.ToLower(e.Disambiguation), func(r rune) bool { return !unicode.IsLetter(r) }), "clean")
}

func first(a, b bool) int {
	switch {
	case a == b:
		return 0
	case a:
		return -1
	default:
		return 1
	}
}
