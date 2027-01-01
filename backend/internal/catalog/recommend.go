package catalog

import (
	"cmp"
	"slices"
	"strings"
)

func (in Recommendation) Valid() bool {
	if in.Limit < 1 || in.Limit > 20 || len(in.ExcludeMBIDs) > 100 {
		return false
	}
	for _, x := range in.ExcludeMBIDs {
		if !ValidID(x) {
			return false
		}
	}
	switch in.Mode {
	case "playlist":
		return in.PlaylistID > 0 && len(in.SeedTrackIDs) == 0 && in.SeedMBID == ""
	case "radio":
		if in.PlaylistID != 0 {
			return false
		}
		if in.SeedMBID != "" {
			return ValidID(in.SeedMBID) && len(in.SeedTrackIDs) == 0
		}
		if len(in.SeedTrackIDs) == 0 || len(in.SeedTrackIDs) > 8 {
			return false
		}
		for i, id := range in.SeedTrackIDs {
			if id <= 0 || slices.Contains(in.SeedTrackIDs[:i], id) {
				return false
			}
		}
		return true
	default:
		return false
	}
}

type Seed struct {
	Record
	Position    int // original zero-based position, before filtering unlinked tracks
	BPM         float64
	Camelot     string
	Neighbors   []string
	FromLibrary bool // personal seed backed by current Library evidence
}

type Suggestion struct {
	Hit
	Harmonic     bool
	Preference   int // Personal tie-break; never qualifies a recording on its own.
	LibraryMatch bool
}

func intersects(a, b []string) bool {
	for _, id := range a {
		if slices.Contains(b, id) {
			return true
		}
	}
	return false
}

func label(prefix, name, fallback string) string {
	if name == "" || len([]rune(name)) > 60 {
		return fallback
	}
	return prefix + name
}

type rankedSuggestion struct {
	entry                                             Entry
	strongest, coverage, weight, affinity, preference int
	artist                                            string
	libraryMatch                                      bool
}

// Connection describes a verified recording relationship. Personal taste,
// playback permission and UI labels are separate decisions.
func (s Seed) Connection(row Record) (rank int, affinity int, reason string) {
	switch index := slices.Index(s.RelatedMBIDs, row.MBID); {
	case index >= 0:
		return 5, index + 1, label("Similar to ", s.Title, "Related recording")
	case intersects(s.Groups(), row.Groups()):
		reason = "From the same album"
		if s.AlbumMBID != "" && slices.Contains(row.Groups(), s.AlbumMBID) {
			reason = label("Also on ", s.Album, reason)
		}
		return 4, 0, reason
	case intersects(row.ArtistMBIDs, s.ArtistMBIDs):
		return 3, 0, label("More by ", row.Artist, "Same artist")
	case intersects(row.ArtistMBIDs, s.Neighbors):
		return 2, 0, label("Related to ", s.Artist, "Related artist")
	default:
		return 0, 0, ""
	}
}

// Evidence is combined across representative seeds. Distinct recordings may
// share a work or title. Neither text matching nor a provider name is a vote.
func rankSuggestions(seeds []Seed, hits []Suggestion) []rankedSuggestion {
	var ranked []rankedSuggestion
	for _, hit := range hits {
		row := hit.Record
		c := rankedSuggestion{entry: hit.Entry, weight: row.Weight, preference: hit.Preference, libraryMatch: hit.LibraryMatch}
		if len(row.ArtistMBIDs) > 0 {
			c.artist = row.ArtistMBIDs[0]
		}
		for _, s := range seeds {
			rank, affinity, reason := s.Connection(row)
			if rank == 0 {
				continue
			}
			c.libraryMatch = c.libraryMatch || s.FromLibrary
			if affinity > 0 && (c.affinity == 0 || affinity < c.affinity) {
				c.affinity = affinity
			}
			c.coverage++
			if rank > c.strongest {
				c.strongest = rank
				c.entry.Reason = reason
			}
		}
		if hit.Harmonic {
			c.coverage++
			if c.strongest == 0 {
				c.strongest = 1
				c.entry.Reason = "Similar tempo and key"
			}
		}
		if c.strongest != 0 {
			ranked = append(ranked, c)
		}
	}
	slices.SortFunc(ranked, func(a, b rankedSuggestion) int {
		if a.libraryMatch != b.libraryMatch {
			if a.libraryMatch {
				return -1
			}
			return 1
		}
		return cmp.Or(cmp.Compare(b.coverage, a.coverage), cmp.Compare(b.strongest, a.strongest),
			cmp.Compare(a.affinity, b.affinity), cmp.Compare(b.preference, a.preference),
			cmp.Compare(b.weight, a.weight), strings.Compare(a.entry.MBID, b.entry.MBID))
	})
	return ranked
}

// ForYou takes the best remaining recording per artist on each pass. Apply
// this before the shelf limit so two deep discographies cannot fill the page.
func ForYou(seeds []Seed, hits []Suggestion) []Entry {
	ranked := rankSuggestions(seeds, hits)
	out := make([]Entry, 0, min(20, len(ranked)))
	for len(ranked) > 0 {
		seen := make(map[string]bool)
		rest := ranked[:0]
		for _, row := range ranked {
			if seen[row.artist] {
				rest = append(rest, row)
				continue
			}
			seen[row.artist] = true
			out = append(out, row.entry)
			if len(out) == 20 {
				return out
			}
		}
		ranked = rest
	}
	return out
}

func Suggestions(seeds []Seed, hits []Suggestion) []Entry {
	ranked := rankSuggestions(seeds, hits)
	// Keep the best result, then avoid consecutive repeats when another matching
	// artist is available. Return one spare for pagination, not an entire radio.
	out := make([]Entry, 0, min(21, len(ranked)))
	last := ""
	for len(ranked) > 0 && len(out) < 21 {
		next := 0
		if last != "" {
			for i, c := range ranked {
				if c.artist != last {
					next = i
					break
				}
			}
		}
		selected := ranked[next]
		last = selected.artist
		out = append(out, selected.entry)
		ranked = slices.Delete(ranked, next, next+1)
	}
	return out
}
