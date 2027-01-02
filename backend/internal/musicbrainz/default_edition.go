package musicbrainz

import (
	"cmp"
	"slices"
	"time"
)

// DefaultEdition picks the edition a listener sees first, and the one a song
// is saved from when they never chose. Every client must get the same answer,
// so the choice depends on the editions alone and never on their order, unless
// none of them has a date.
func DefaultEdition(editions []DiscoverEdition) (DiscoverEdition, bool) {
	best := -1
	for i := range editions {
		if editions[i].DiscCount > 0 && (best < 0 || compareEditions(editions[i], editions[best]) < 0) {
			best = i
		}
	}
	if best < 0 {
		return DiscoverEdition{}, false
	}
	return editions[best], true
}

// compareEditions prefers an official edition with a full date, then any dated
// one. Simultaneous releases are common: take digital before physical, then
// worldwide before one country.
func compareEditions(a, b DiscoverEdition) int {
	if byClass := cmp.Compare(editionClass(a), editionClass(b)); byClass != 0 {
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

func editionClass(e DiscoverEdition) int {
	_, err := time.Parse(time.DateOnly, e.Date)
	switch {
	case err == nil && e.Status == "Official":
		return 0
	case e.Date != "":
		return 1
	default:
		return 2
	}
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
