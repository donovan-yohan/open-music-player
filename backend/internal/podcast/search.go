package podcast

import (
	"cmp"
	"slices"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/openmusicplayer/backend/internal/textfold"
)

type episodeMatch struct {
	episode *Episode
	score   int
}

// Search ranks references, then copies only the requested window. The published
// episodes stay in feed order for other readers.
func Search(shows []*Show, q string, now time.Time, offset, limit int) Page {
	query := episodeWords(q)
	page := Page{Results: []Episode{}}
	if query == "" && strings.TrimSpace(q) != "" {
		return page
	}
	// A recognized show name or alias at the start scopes the whole query. A
	// mention of that name in a different show's notes isn't a subscription match.
	scope := make([]int, len(shows))
	longest := 0
	for i, show := range shows {
		for _, name := range append([]string{show.Title}, show.Aliases...) {
			name = episodeWords(name)
			if query == name || strings.HasPrefix(query, name+" ") {
				scope[i] = max(scope[i], len(name))
				longest = max(longest, scope[i])
			}
		}
	}
	terms, prefix, period := calendarTerms(strings.Fields(query[longest:]), now)
	page.Period, page.ShowMatch = period, longest > 0
	var matches []episodeMatch
	for i, show := range shows {
		if scope[i] != longest {
			continue
		}
		name := episodeWords(show.Title)
		for j := range show.Episodes {
			e := &show.Episodes[j]
			if !strings.HasPrefix(e.Date, prefix) {
				continue
			}
			if score := e.score(name, terms); score >= 0 {
				matches = append(matches, episodeMatch{e, score})
			}
		}
	}
	slices.SortFunc(matches, func(a, b episodeMatch) int {
		if a.score != b.score {
			return cmp.Compare(b.score, a.score)
		}
		if order := b.episode.PublishedAt.Compare(a.episode.PublishedAt); order != 0 {
			return order
		}
		return cmp.Compare(a.episode.ID, b.episode.ID)
	})
	start := min(max(offset, 0), len(matches))
	end := start + min(max(limit, 0), len(matches)-start)
	for _, m := range matches[start:end] {
		page.Results = append(page.Results, *m.episode)
	}
	page.HasMore = end < len(matches)
	return page
}

// Only a trailing calendar expression is special. "June Carter" is text.
// Date already uses the feed's display zone; now is supplied in that zone.
func calendarTerms(terms []string, now time.Time) (remaining []string, prefix, label string) {
	n := len(terms)
	if n >= 2 && terms[n-2] == "last" && terms[n-1] == "month" {
		previous := time.Date(now.Year(), now.Month()-1, 1, 0, 0, 0, 0, time.UTC)
		return terms[:n-2], previous.Format("2006-01"), previous.Format("January 2006")
	}
	year := now.Year()
	if n > 0 && len(terms[n-1]) == 4 {
		if t, err := time.Parse("2006", terms[n-1]); err == nil && t.Year() >= 1900 && t.Year() < 2100 {
			year = t.Year()
			n--
			prefix, label = terms[n], terms[n]
		}
	}
	if n > 0 {
		last := terms[n-1]
		for m := time.January; m <= time.December; m++ {
			name := strings.ToLower(m.String())
			if last == name || last == name[:3] || (m == time.September && last == "sept") {
				if prefix == "" && m > now.Month() {
					year--
				}
				start := time.Date(year, m, 1, 0, 0, 0, 0, time.UTC)
				return terms[:n-1], start.Format("2006-01"), start.Format("January 2006")
			}
		}
	}
	return terms[:n], prefix, label
}

func (e *Episode) score(show string, terms []string) int {
	score := 0
	for _, term := range terms {
		switch {
		case hasTerm(e.titleWords, term):
			score += 2
		case hasTerm(show, term):
			score++
		case !hasTerm(e.noteWords, term):
			return -1
		}
	}
	return score
}

// Avoid allocating or splitting long descriptions during a query. Words can
// match prefixes, but episode numbers must match the whole number.
func hasTerm(words, term string) bool {
	if first, _ := utf8.DecodeRuneInString(term); unicode.IsDigit(first) {
		return words == term || strings.HasPrefix(words, term+" ") || strings.HasSuffix(words, " "+term) ||
			strings.Contains(words, " "+term+" ")
	}
	return strings.HasPrefix(words, term) || strings.Contains(words, " "+term)
}

// Split the show abbreviation from a joined episode number before indexing.
func episodeWords(s string) string {
	var b strings.Builder
	var prev rune
	for _, r := range textfold.Words(s) {
		if unicode.IsLetter(prev) && unicode.IsDigit(r) || unicode.IsDigit(prev) && unicode.IsLetter(r) {
			b.WriteByte(' ')
		}
		b.WriteRune(r)
		prev = r
	}
	return b.String()
}
