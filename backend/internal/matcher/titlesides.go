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
	divider = regexp.MustCompile(`\s+[-–—]+\s*|\s*[-–—]+\s+|\s*(?:\||//)\s*`)

	// Text that opens a quote or bracket and has not closed it yet.
	unclosed = regexp.MustCompile(`(?:^|[\s)\]】])["“\'‘’][^"”\'’]*$|[(（\[{【「『][^)）\]}】」』]*$`)

	bracketed = regexp.MustCompile(`\s*[(（\[{【][^)）\]}】]*[)）\]}】]`)
	// A side that only describes the upload, as in "Song by Artist - Lyrics".
	uploadLabel = regexp.MustCompile(`^(?:official |full |with |eng(?:lish)? )*(?:lyrics?|lyric video|music video|video|mv|m v|audio|karaoke)$`)
	// A video label after a name, as in "Song - Artist MV".
	videoLabel     = regexp.MustCompile(`(?i)\s+(?:official\s+)?(?:mv|m/v|music\s+video)\s*$`)
	trailingCredit = regexp.MustCompile(`(?i)\s+(?:feat\.?|ft\.?|featuring)\s.*$`)
	uploaderNoise  = regexp.MustCompile(`(?i)\s*(?:-\s*topic|vevo|official(?:\s+(?:channel|youtube(?:\s+channel)?))?)\s*$`)
	quoted         = regexp.MustCompile("^[\"“「『]([^\"”」』]+)[\"”」』]$")
	versionLabel   = regexp.MustCompile(`(?i)\b(?:remix|edit|mix|version|ver|cover|live|acoustic|instrumental|karaoke|slowed|reverb|sped|speed|nightcore|bootleg|flip|rework|mashup|vip|demo|extended|clean|explicit|remaster(?:ed)?|feat|ft|lyrics?|letra)\b|(?:^|[^\p{Katakana}ー])フル(?:バージョン|コーラス|サイズ)?(?:$|[^\p{Katakana}ー])|歌詞`)
)

// TitleSides holds the text before and after the divider in an upload title.
// One side names the artist and the other names the song.
type TitleSides struct {
	First  string
	Second string
}

// maxTitleBytes bounds the divider scan. Real upload titles are far shorter.
const maxTitleBytes = 1024

// SplitTitle divides a title at its first dash, pipe or double slash that has a
// name on both sides.
func SplitTitle(title string) (TitleSides, bool) {
	if len(title) > maxTitleBytes {
		return TitleSides{}, false
	}
	for _, at := range divider.FindAllStringIndex(title, -1) {
		sides := TitleSides{First: strings.TrimSpace(title[:at[0]]), Second: strings.TrimSpace(title[at[1]:])}
		first, second := NameKey(sides.First), NameKey(sides.Second)
		if first == "" || second == "" || unclosed.MatchString(sides.First) ||
			uploadLabel.MatchString(first) || uploadLabel.MatchString(second) {
			continue
		}
		return sides, true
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
	artist = videoLabel.ReplaceAllString(artist, "")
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
	bare := bracketed.ReplaceAllString(value, "")
	// "Official Music Video" on its own is an upload label, not a name.
	if !uploadLabel.MatchString(textfold.Words(bare)) {
		bare = videoLabel.ReplaceAllString(bare, "")
	}
	if bare = textfold.Words(trailingCredit.ReplaceAllString(bare, "")); bare != "" {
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
