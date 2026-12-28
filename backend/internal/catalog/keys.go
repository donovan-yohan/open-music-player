package catalog

import (
	"slices"
	"strings"
	"unicode/utf8"

	"github.com/openmusicplayer/backend/internal/romaji"
	"github.com/openmusicplayer/backend/internal/textfold"
)

// Fold on both sides, not in a database expression for every keystroke. Explicit
// readings and kana are useful; guessing a reading for every Han name isn't.
func (r Record) Keys() (title string, terms []string) {
	title = textfold.Words(r.Title)
	if title == "" {
		title = textfold.Fold(r.Title)
	}
	if utf8.RuneCountInString(title) > 180 {
		title = string([]rune(title)[:180])
	}
	seen := make(map[string]bool)
	add := func(s string) {
		if len(s) > 0 && len(s) <= 1024 && !seen[s] {
			terms = append(terms, s)
			seen[s] = true
		}
	}
	for _, values := range [][]string{{r.Title, r.Artist, r.Version}, r.Credits, r.Aliases} {
		for _, value := range values {
			words := textfold.Words(value)
			for _, term := range strings.Fields(words) {
				add(term)
			}
			if key := kanaKey(words); key != "" {
				add(key)
			}
		}
	}
	if terms == nil {
		terms = []string{}
	}
	return title, terms
}

func kanaKey(s string) string {
	if !romaji.HasJapanese(s) {
		return ""
	}
	kana := strings.ReplaceAll(romaji.FromKana(s), " ", "")
	if kana == "" || strings.ContainsFunc(kana, func(r rune) bool { return r < 'a' || r > 'z' }) {
		return ""
	}
	return "~" + romaji.Loosen(kana) + romaji.Whole
}

func (r Record) Groups() []string {
	ids := r.AlbumMBIDs
	if r.AlbumMBID != "" && !slices.Contains(ids, r.AlbumMBID) {
		ids = append(slices.Clone(ids), r.AlbumMBID)
	}
	if ids == nil {
		return []string{}
	}
	return ids
}
