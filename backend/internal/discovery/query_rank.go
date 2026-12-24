package discovery

import (
	"regexp"
	"slices"
	"strings"
	"unicode"

	"github.com/openmusicplayer/backend/internal/textfold"
)

var (
	alteredUpload = regexp.MustCompile(`\b(?:slowed|reverb|sped up|speed up|nightcore|8d|bass boosted|karaoke|instrumental|cover|covered|reaction|reacts?|tutorial|lesson|how to play|mashup|remix|bootleg|live|loop|\d+ hours?|teaser|trailer)\b`)

	queryFiller = map[string]bool{
		"a": true, "an": true, "and": true, "audio": true, "by": true, "feat": true, "featuring": true, "ft": true,
		"of": true, "official": true, "song": true, "the": true, "video": true,
	}
)

// rankByQuery moves results that match more of the typed words up, and altered
// versions nobody asked for down. Ties keep the provider's order.
func rankByQuery(query string, items []Candidate) []Candidate {
	words := queryWords(query)
	if len(items) < 2 || len(words) == 0 {
		return items
	}
	queryText := textfold.Words(query)
	type ranked struct {
		item    Candidate
		match   int
		altered bool
	}
	rows := make([]ranked, len(items))
	for i, item := range items {
		text := textfold.Words(item.Title + " " + item.Artist + " " + item.Uploader)
		rows[i] = ranked{item: item, match: wordMatch(words, text)}
		// Romaji cannot be compared with Japanese script, so trust the provider.
		if isLatin(queryText) && !isLatin(textfold.Words(item.Title)) {
			rows[i].match = 2
		} else if isLatin(queryText) && !isLatin(textfold.Words(item.Artist)) {
			rows[i].match = min(2, rows[i].match+1)
		}
		for _, label := range alteredUpload.FindAllString(textfold.Words(item.Title), -1) {
			if !strings.Contains(queryText, label) {
				rows[i].altered = true
			}
		}
	}
	slices.SortStableFunc(rows, func(a, b ranked) int {
		if a.match != b.match {
			return b.match - a.match
		}
		if a.altered != b.altered {
			if a.altered {
				return 1
			}
			return -1
		}
		return 0
	})
	out := make([]Candidate, len(rows))
	for i, row := range rows {
		out[i] = row.item
	}
	return out
}

func queryWords(query string) []string {
	all := strings.Fields(textfold.Words(query))
	words := slices.DeleteFunc(slices.Clone(all), func(word string) bool { return queryFiller[word] })
	if len(words) == 0 {
		return all
	}
	return words
}

// wordMatch is 2 when every word appears, 1 when at least half do, else 0.
func wordMatch(words []string, text string) int {
	found := 0
	padded := " " + text
	for _, word := range words {
		// A word may be the start of a longer one. Scripts without spaces match anywhere.
		if strings.Contains(padded, " "+word) || (!isLatin(word) && strings.Contains(text, word)) {
			found++
		}
	}
	switch {
	case found == len(words):
		return 2
	case found*2 >= len(words):
		return 1
	}
	return 0
}

func isLatin(text string) bool {
	return !strings.ContainsFunc(text, func(r rune) bool { return unicode.IsLetter(r) && !unicode.Is(unicode.Latin, r) })
}
