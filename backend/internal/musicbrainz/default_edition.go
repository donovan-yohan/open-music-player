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
// An edition of videos, of another mix or with words cut out comes later still,
// because it isn't the music that the album's songs are known by.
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
// one. Simultaneous releases are common: take digital before physical, then
// worldwide before one country.
func compareEditions(a, b DiscoverEdition) int {
	if byClass := cmp.Compare(editionClass(a, false), editionClass(b, false)); byClass != 0 {
		return byClass
	}
	if a.Date == "" && b.Date == "" {
		return 0 // first listed
	}
	return cmp.Or(
		cmp.Compare(a.Date, b.Date),
		first(slices.Contains(a.Formats, "Digital Media"), slices.Contains(b.Formats, "Digital Media")),
		first(a.Country == "XW", b.Country == "XW"),
		cmp.Compare(a.ReleaseMBID, b.ReleaseMBID),
	)
}

func editionClass(e DiscoverEdition, expanded bool) int {
	_, err := time.Parse(time.DateOnly, e.Date)
	switch official := e.Status == "Official"; {
	case e.ListedTracks != nil && *e.ListedTracks == 0:
		return 6 // nothing to play
	case e.Date == "":
		return 5
	case !official:
		return 4
	case altered(e):
		return 3
	case expanded:
		return 2
	case err != nil:
		return 1
	}
	return 0
}

// altered tells an edition of videos, of another mix or with words cut out by
// its discs and by the note that MusicBrainz tells otherwise equal ones apart by.
func altered(e DiscoverEdition) bool {
	words := strings.FieldsFunc(strings.ToLower(e.Disambiguation), func(r rune) bool { return !unicode.IsLetter(r) && !unicode.IsDigit(r) })
	return slices.ContainsFunc(words, func(word string) bool { return slices.Contains(alteredWords, word) }) ||
		len(e.Formats) > 0 && !slices.ContainsFunc(e.Formats, func(format string) bool { return !slices.Contains(videoFormats, format) })
}

// “360 Reality Audio” is a mix, and “360 Sound” an old stereo label.
var (
	alteredWords = []string{"video", "videos", "mv", "visual", "atmos", "reality", "instrumental", "instrumentals", "karaoke", "clean", "censored", "edited"}
	videoFormats = []string{"DVD", "DVD-Video", "Blu-ray", "HD-DVD", "VHS", "Betamax", "LaserDisc", "VCD", "SVCD", "UMD", "VHD", "Betacam SP"}
)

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
