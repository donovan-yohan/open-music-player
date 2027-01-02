package metadataindex

import (
	"strings"
	"testing"
)

func TestOneSlip(t *testing.T) {
	for _, tt := range []struct {
		typed, name string
		want        bool
	}{
		{"billie ellish", "billie eilish", true}, // another letter
		{"taylor swft", "taylor swift", true},    // one missing
		{"adelle", "adele", true},                // one too many, doubled
		{"radiohaed", "radiohead", true},         // swapped
		{"aabb", "abab", true},
		{"adele", "adele", false},
		{"adleele", "adele", false},
		{"bilie ellish", "billie eilish", false}, // one in each word
		{"abc band", "abd band", false},          // short words are often other words
		{"u2 live", "u3 live", false},
		{"뉴진스 ditt", "뉴진스 ditto", true}, // the other words can be anything
		{"new jeans", "newjeans", false},
	} {
		if slipped(tt.typed, tt.name) != tt.want {
			t.Errorf("%q for %q: want %v", tt.typed, tt.name, tt.want)
		}
	}
	// What the index is asked for is what counts as a slip.
	for _, word := range []string{"abba", "eilish"} {
		near := edits(word)
		if want := 51*len(word) + 26 + len(word) - 1; len(near) > want || len(near) < want-2*len(word) {
			t.Errorf("%d words near %q; want about %d", len(near), word, want)
		}
		for _, other := range near {
			if !slipped(word, other) {
				t.Errorf("%q isn't one slip from %q", other, word)
			}
		}
	}
}

// However long the search, a guess reads a fixed number of short lists.
func TestGuessesAreBounded(t *testing.T) {
	for _, text := range []string{
		strings.TrimSpace(strings.Repeat("abcdefghijklmnop ", 9)),
		strings.Repeat("a", 160), strings.TrimSpace(strings.Repeat("abcd ", 32)),
	} {
		words := strings.Fields(text)
		lanes := append(misspelled(words), misspelledName(words[0])...)
		terms, rows := 0, 0
		for _, l := range lanes {
			terms += strings.Count(l.match, " OR ") + 1
			rows += l.limit
		}
		if len(lanes) > 5 || terms > 5000 || rows > 500 || len(readings(text)) > 8 {
			t.Errorf("%.20q reads %d lists of %d words and %d rows", text, len(lanes), terms, rows)
		}
	}
}
