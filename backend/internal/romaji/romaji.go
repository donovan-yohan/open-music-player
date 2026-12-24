// Package romaji compares romanized Japanese loosely, because people spell it
// many ways: shinzou, shinzo and sinzō are the same word. The keys it produces
// are for matching only and are never shown.
package romaji

import (
	"strings"
	"unicode"

	"github.com/openmusicplayer/backend/internal/textfold"
)

const (
	// MaxKey bounds one stored key. Longer queries are cut to match.
	MaxKey = 64
	// MinPrefix is the shortest key that may match the start of a longer one.
	// Shorter keys collide with English ("to me" is also the start of 止めて), so
	// they must equal a whole name instead.
	MinPrefix = 5
	// MinWhole is the shortest key that may match a whole name.
	MinWhole = 3
	// Whole marks a stored key that is a complete name.
	Whole = "."

	maxQueryWords = 12
)

// spellings maps the common romanizations of a sound onto one of them. Where two
// entries start at the same letter, the first listed wins.
var spellings = strings.NewReplacer(
	"cchi", "tti", "tchi", "tti", "cch", "tty", "tch", "tty", "chi", "ti", "ch", "ty",
	"shi", "si", "sh", "sy",
	"jji", "zzi", "jj", "zzy", "ji", "zi", "jy", "zy", "j", "zy",
	"tsu", "tu", "dzu", "zu", "du", "zu", "di", "zi", "fu", "hu",
	"wo", "o", "v", "b",
	"mb", "nb", "mp", "np", "mm", "nm",
)

// Loosen reduces folded, unspaced romaji to its comparison key: one spelling per
// sound, and long vowels written short.
func Loosen(value string) string {
	value = spellings.Replace(value)
	key := make([]byte, 0, len(value))
	var prev byte
	for i := 0; i < len(value) && len(key) < MaxKey; i++ {
		c := value[i]
		switch {
		case c == prev && strings.IndexByte("aeioun", c) >= 0,
			c == 'u' && prev == 'o',
			c == 'i' && prev == 'e',
			c == 'h' && prev == 'o' && (i+1 == len(value) || strings.IndexByte("aeiouy", value[i+1]) < 0):
			continue
		}
		key = append(key, c)
		prev = c
	}
	return string(key)
}

// Query builds a tsquery over stored keys for what someone typed, or "" when the
// text cannot be romaji. field is a tsvector weight (A title, B artist, C album),
// or "" for any field. The words may name one field, or two fields in turn, such
// as an artist and then a title. Every lexeme is [a-z0-9.], so quoting is safe.
func Query(search, field string) string {
	folded := textfold.Words(search)
	if strings.ContainsFunc(folded, func(r rune) bool { return r != ' ' && !isASCIIWord(r) }) {
		return ""
	}
	words := strings.Fields(folded)
	if len(words) == 0 || len(words) > maxQueryWords {
		return ""
	}
	var options []string
	if whole := term(words, field); whole != "" {
		options = append(options, whole)
	}
	for i := 1; i < len(words); i++ {
		first, second := term(words[:i], field), term(words[i:], field)
		if first != "" && second != "" {
			options = append(options, "("+first+" & "+second+")")
		}
	}
	return strings.Join(options, " | ")
}

func term(words []string, field string) string {
	key := Loosen(strings.Join(words, ""))
	switch {
	case len(key) >= MinPrefix:
		return "'" + key + "':*" + field
	case len(key) >= MinWhole && len(words) == 1:
		if field != "" {
			field = ":" + field
		}
		return "'" + key + Whole + "'" + field
	}
	return ""
}

// HasJapanese reports whether value contains kana or kanji. Chinese titles share
// the kanji and are not told apart.
func HasJapanese(value string) bool {
	return strings.ContainsFunc(value, func(r rune) bool {
		return unicode.In(r, unicode.Hiragana, unicode.Katakana, unicode.Han)
	})
}

func isASCIIWord(r rune) bool {
	return r >= 'a' && r <= 'z' || r >= '0' && r <= '9'
}
