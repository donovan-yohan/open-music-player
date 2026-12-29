package taste

import (
	"slices"
	"strings"
	"time"

	"github.com/openmusicplayer/backend/internal/catalog"
)

const ReleaseDays = 90

type Picks struct {
	Revision  string          `json:"revision"`
	Source    string          `json:"source"`
	IndexAsOf *time.Time      `json:"indexAsOf,omitempty"`
	Status    string          `json:"status"`
	Songs     []catalog.Entry `json:"songs"`
	Releases  []catalog.Entry `json:"releases"`
}

func Empty(revision, source, status string) Picks {
	return Picks{Revision: revision, Source: source, Status: status, Songs: []catalog.Entry{}, Releases: []catalog.Entry{}}
}

// The two shelves are disjoint. Only a complete first-release date can put a
// recording in Release radar. An album edition date never fills a missing day.
func (i Index) Rank(revision, source string, now time.Time, seeds []catalog.Seed, hits []catalog.Hit) Picks {
	p := Empty(revision, source, "empty")
	through := now.Format(time.DateOnly)
	from := now.AddDate(0, 0, 1-ReleaseDays).Format(time.DateOnly)
	var songs, releases []catalog.Suggestion
	seen := make(map[string]bool)
	for _, hit := range hits {
		r := hit.Record
		if seen[r.MBID] || hit.Entry.TrackID != 0 || i.Known(r.Artist, r.Title) || r.ReleaseDate > through {
			continue
		}
		seen[r.MBID] = true
		s := catalog.Suggestion{Hit: hit, Preference: i.Affinity(r.Artist, r.Title)}
		if len(r.ReleaseDate) == len(time.DateOnly) && r.ReleaseDate >= from {
			releases = append(releases, s)
		} else {
			songs = append(songs, s)
		}
	}
	p.Songs = top(seeds, songs)
	// Select days before limiting. An artist with a deep catalog of better-
	// known songs should not crowd today's new recording off the shelf.
	slices.SortFunc(releases, func(a, b catalog.Suggestion) int {
		return strings.Compare(b.Record.ReleaseDate, a.Record.ReleaseDate)
	})
	for len(releases) > 0 && len(p.Releases) < 20 {
		n := 1
		for n < len(releases) && releases[n].Record.ReleaseDate == releases[0].Record.ReleaseDate {
			n++
		}
		day := catalog.Suggestions(seeds, releases[:n])
		p.Releases = append(p.Releases, day[:min(20-len(p.Releases), len(day))]...)
		releases = releases[n:]
	}
	if len(p.Songs)+len(p.Releases) > 0 {
		p.Status = "ready"
	}
	return p
}

func top(seeds []catalog.Seed, rows []catalog.Suggestion) []catalog.Entry {
	ordered := catalog.Suggestions(seeds, rows)
	return ordered[:min(20, len(ordered))]
}
