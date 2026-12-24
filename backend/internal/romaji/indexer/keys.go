package indexer

import (
	"sort"
	"strings"

	"github.com/ikawaha/kagome-dict/ipa"
	"github.com/ikawaha/kagome/v2/tokenizer"

	"github.com/openmusicplayer/backend/internal/romaji"
	"github.com/openmusicplayer/backend/internal/textfold"
)

// Version changes whenever stored keys would come out differently: here, in the
// romaji package, in the artist list or in the dictionary. Older rows are redone.
const Version = 1

// Names are the texts one search row covers: the track's own, plus a user's edits.
type Names struct {
	Title, Artist, Album []string
}

type reader struct {
	tokens *tokenizer.Tokenizer
}

// newReader loads the dictionary, about 90 MB, which kagome then keeps for the
// life of the process. Only the short-lived child process may call it.
func newReader() (*reader, error) {
	tokens, err := tokenizer.New(ipa.Dict(), tokenizer.OmitBosEos())
	if err != nil {
		return nil, err
	}
	return &reader{tokens: tokens}, nil
}

// word is one dictionary word in kana or ASCII. said and written differ for the
// particles は and へ, which people romanize either way.
type word struct {
	said, written string
	starts        bool // a search may begin here
}

// keys returns the search keys as tsvector text, with titles, artists and albums
// at weights A, B and C. It is empty when no name contains Japanese.
func (r *reader) keys(names Names) string {
	fields := [][]string{names.Title, names.Artist, names.Album}
	japanese := false
	for _, values := range fields {
		for _, value := range values {
			japanese = japanese || romaji.HasJapanese(value)
		}
	}
	if !japanese {
		return ""
	}
	positions := map[string]string{}
	for i, position := range []string{"1A", "2B", "3C"} {
		found := map[string]bool{}
		for _, value := range fields[i] {
			r.addKeys(found, value, position == "2B")
		}
		for key := range found {
			if positions[key] != "" {
				positions[key] += ","
			}
			positions[key] += position
		}
	}
	lexemes := make([]string, 0, len(positions))
	for key, position := range positions {
		lexemes = append(lexemes, "'"+key+"':"+position)
	}
	sort.Strings(lexemes)
	return strings.Join(lexemes, " ")
}

func (r *reader) addKeys(found map[string]bool, value string, artist bool) {
	runs := r.read(value)
	for _, run := range runs {
		for i := range run {
			if !run[i].starts {
				continue
			}
			rest := run[i:]
			if artist && len(runs) == 1 {
				// Names are typed in either order.
				rest = append(append([]word{}, run[i:]...), run[:i]...)
			}
			for _, key := range spell(rest) {
				if len(key) >= romaji.MinPrefix {
					found[key] = true
				}
				if len(runs) == 1 && i == 0 && len(key) >= romaji.MinWhole {
					found[key+romaji.Whole] = true
				}
			}
			if artist {
				for _, key := range spell(run[i : i+1]) {
					if len(key) > romaji.MinWhole {
						found[key+romaji.Whole] = true
					}
				}
			}
		}
	}
}

// spell joins words before converting them, since sounds run across them.
func spell(words []word) [2]string {
	var said, written strings.Builder
	for _, w := range words {
		// Every kana yields at most a few letters, so this is always enough.
		if said.Len() > 8*romaji.MaxKey {
			break
		}
		said.WriteString(w.said)
		written.WriteString(w.written)
	}
	return [2]string{
		romaji.Loosen(romaji.FromKana(said.String())),
		romaji.Loosen(romaji.FromKana(written.String())),
	}
}

// read splits a name into runs of words with known readings. A word with no
// reading ends a run, so nothing matches across the gap.
func (r *reader) read(value string) [][]word {
	var runs [][]word
	var run []word
	for _, token := range r.tokens.Tokenize(knownArtists.Replace(textfold.Words(value))) {
		if strings.TrimSpace(token.Surface) == "" {
			continue
		}
		said, _ := token.Pronunciation()
		written, _ := token.Reading()
		if !romaji.IsKana(said) || !romaji.IsKana(written) {
			if !romaji.IsKana(token.Surface) && !isASCII(token.Surface) {
				if len(run) > 0 {
					runs = append(runs, run)
				}
				run = nil
				continue
			}
			said, written = token.Surface, token.Surface
		}
		kind := token.POS()[0]
		run = append(run, word{
			said:    said,
			written: written,
			starts: len(run) == 0 ||
				kind != "助詞" && kind != "助動詞" && !romaji.StartsMidSound(token.Surface),
		})
	}
	if len(run) > 0 {
		runs = append(runs, run)
	}
	return runs
}

func isASCII(value string) bool {
	return !strings.ContainsFunc(value, func(r rune) bool { return r > 127 })
}
