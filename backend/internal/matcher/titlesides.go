package matcher

import (
	"regexp"
	"slices"
	"strings"

	"github.com/openmusicplayer/backend/internal/textfold"
)

var (
	// A dash only divides a title when it has a space beside it. Otherwise it
	// belongs to a name, as in Jay-Z or MACROSS 82-99.
	dashDivider = regexp.MustCompile(`\s+[-–—]+\s*|\s*[-–—]+\s+`)
	pipeDivider = regexp.MustCompile(`\s*(?:\||//)\s*`)

	// Text that opens a quote or bracket and has not closed it yet.
	unclosed = regexp.MustCompile(`(?:^|[\s)\]】])["“\'‘’][^"”\'’]*$|[(\[{【「『][^)\]}】」』]*$`)

	bracketed = regexp.MustCompile(`\s*[(\[{【][^)\]}】]*[)\]}】]`)
	// A side that only describes the upload, as in "Song by Artist - Lyrics".
	uploadLabel    = regexp.MustCompile(`^(?:official |full |with |eng(?:lish)? )*(?:lyrics?|lyric video|music video|video|audio|karaoke)$`)
	trailingCredit = regexp.MustCompile(`(?i)\s+(?:feat\.?|ft\.?|featuring)\s.*$`)
	uploaderNoise  = regexp.MustCompile(`(?i)\s*(?:-\s*topic|vevo|official(?:\s+(?:channel|youtube(?:\s+channel)?))?)\s*$`)
	quoted         = regexp.MustCompile("^[\"“「『]([^\"”」』]+)[\"”」』]$")
	versionLabel   = regexp.MustCompile(`(?i)\b(?:remix|edit|mix|version|ver|cover|live|acoustic|instrumental|karaoke|slowed|reverb|sped|speed|nightcore|bootleg|flip|rework|mashup|vip|demo|extended|clean|explicit|remaster(?:ed)?|feat|ft|lyrics?)\b`)
)

// TitleSides holds the text before and after the divider in an upload title.
// One side names the artist and the other names the song.
type TitleSides struct {
	First  string
	Second string
}

// SplitTitle divides a title at its first dash, or at its first pipe or double
// slash when it has no dash.
func SplitTitle(title string) (TitleSides, bool) {
	for _, divider := range []*regexp.Regexp{dashDivider, pipeDivider} {
		for _, at := range divider.FindAllStringIndex(title, -1) {
			sides := TitleSides{First: strings.TrimSpace(title[:at[0]]), Second: strings.TrimSpace(title[at[1]:])}
			if unclosed.MatchString(sides.First) || uploadLabel.MatchString(NameKey(sides.First)) || uploadLabel.MatchString(NameKey(sides.Second)) {
				continue
			}
			if textfold.Words(sides.First) != "" && textfold.Words(sides.Second) != "" {
				return sides, true
			}
		}
	}
	return TitleSides{}, false
}

// Names returns the artist and song. Version labels such as "(Slowed)" describe
// the song, so they move to it when they were written after the artist.
func (s TitleSides) Names(artistSecond bool) (artist, song string) {
	if !artistSecond {
		return unquote(s.First), unquote(s.Second)
	}
	song = unquote(s.First)
	name, sections, _ := strings.Cut(s.Second, "|")
	artist = bracketed.ReplaceAllStringFunc(name, func(label string) string {
		if !IsVersionLabel(label) {
			return label
		}
		song += " " + strings.TrimSpace(label)
		return ""
	})
	if credit := trailingCredit.FindString(artist); credit != "" {
		artist = strings.TrimSuffix(artist, credit)
		song += " " + strings.TrimSpace(credit)
	}
	if sections = strings.TrimSpace(sections); sections != "" {
		song += " | " + sections
	}
	return unquote(artist), song
}

// IsVersionLabel reports whether text says which version of a song this is.
func IsVersionLabel(text string) bool { return versionLabel.MatchString(textfold.Fold(text)) }

// NameKey reduces one side of a title, or an uploader, to its comparable name.
func NameKey(value string) string {
	if name, _, found := strings.Cut(value, "|"); found && textfold.Words(name) != "" {
		value = name
	}
	value = uploaderNoise.ReplaceAllString(value, "")
	if bare := textfold.Words(trailingCredit.ReplaceAllString(bracketed.ReplaceAllString(value, ""), "")); bare != "" {
		return bare
	}
	return textfold.Words(value)
}

// SameName reports whether two names use the same words in any order, so
// "米津玄師 Kenshi Yonezu" matches "Kenshi Yonezu 米津玄師".
func SameName(left, right string) bool {
	a, b := strings.Fields(NameKey(left)), strings.Fields(NameKey(right))
	slices.Sort(a)
	slices.Sort(b)
	return len(a) > 0 && slices.Equal(a, b)
}

func (s TitleSides) artistSecond(knownArtists []string) bool {
	for _, artist := range knownArtists {
		first, second := SameName(artist, s.First), SameName(artist, s.Second)
		if first != second {
			return second
		}
	}
	return false
}

func unquote(value string) string {
	value = strings.TrimSpace(value)
	if match := quoted.FindStringSubmatch(value); match != nil {
		return match[1]
	}
	return value
}
