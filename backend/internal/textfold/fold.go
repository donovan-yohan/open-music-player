// Package textfold normalizes text for comparison, so people can type names
// without their accents. Folded text is never shown or stored as a title.
package textfold

import (
	"strings"
	"unicode"

	"golang.org/x/text/unicode/norm"
)

// letters holds Latin letters that Unicode does not decompose into a base
// letter plus an accent.
var letters = strings.NewReplacer(
	"ø", "o", "ł", "l", "đ", "d", "ð", "d", "ı", "i",
	"ß", "ss", "æ", "ae", "œ", "oe", "þ", "th",
)

// Fold lowercases value, removes accents and unifies width variants. It keeps
// kana voicing marks, so が and か stay different.
func Fold(value string) string {
	// Lowercase last: styled capitals only become letters once decomposed.
	decomposed := strings.ToLower(norm.NFKD.String(value))
	stripped := strings.Map(func(r rune) rune {
		if r >= 0x0300 && r <= 0x036f {
			return -1
		}
		return r
	}, decomposed)
	return letters.Replace(norm.NFC.String(stripped))
}

// Words folds value and separates its letters and digits with single spaces.
// Apostrophes join, so "don't" and "dont" are the same word.
func Words(value string) string {
	return strings.Join(strings.Fields(strings.Map(func(r rune) rune {
		switch {
		case unicode.IsLetter(r), unicode.IsDigit(r), unicode.IsMark(r):
			return r
		case r == '\'' || r == '’' || r == '‘' || r == '`':
			return -1
		}
		return ' '
	}, Fold(value))), " ")
}
