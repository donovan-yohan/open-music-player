package discovery

import (
	"context"
	"regexp"
	"strings"
	"unicode"

	"golang.org/x/text/unicode/norm"

	"github.com/openmusicplayer/backend/internal/preview"
)

const (
	// Each YouTube Music row costs a detail read. Stay under its shared slots so
	// one tap reads them together instead of queueing a second round.
	recordingMatchLimit     = 4
	recordingMatchTolerance = 3000 // milliseconds
)

var (
	// These describe the upload, not the performance. Any other suffix, such as
	// Live, Sped Up or a remix credit, stays in the title and prevents a match.
	uploadSuffix = regexp.MustCompile(`(?i)\s*[(\[]\s*(?:official\s+)?(?:music\s+video|lyrics?\s+video|video|audio|visuali[sz]er|lyrics?|m/?v|hd|hq|4k)\s*[)\]]`)
	// A guest credit ends at a bracket or dash, so a version label after it stays.
	featureCredit = regexp.MustCompile(`(?i)\s*[(\[]\s*(?:feat|ft|featuring)\b\.?[^()\[\]–—|-]*[)\]]|\s+(?:feat|ft|featuring)\b\.?\s[^()\[\]–—|-]*`)
	channelSuffix = regexp.MustCompile(`(?i)(?:\s+-\s+topic|vevo)$`)
	titleDivider  = regexp.MustCompile(`\s+[-–—|]\s+`)
	artistDivider = regexp.MustCompile(`(?i)\s*(?:,|&|;|/|\s+x\s+|\s+and\s+|\s+(?:feat|ft|featuring)\b\.?)\s*`)
)

// RecordingFacts are the credited facts of one catalog recording.
type RecordingFacts struct {
	Title    string
	Artists  []string
	LengthMs int
}

// FindRecordingSource searches providers for one catalog recording and returns
// its canonical source key, or "" when no result carries the same artist, title
// and length. A near miss is not returned: it may be a cover or another version.
// The search returns what it has when ctx ends.
func (s *Service) FindRecordingSource(ctx context.Context, facts RecordingFacts) string {
	if matchText(facts.Title) == "" || facts.LengthMs <= 0 || len(facts.Artists) == 0 || matchText(facts.Artists[0]) == "" {
		return ""
	}
	found := s.SearchSources(ctx, facts.Artists[0]+" "+facts.Title, nil, recordingMatchLimit)
	return selectRecordingMatch(facts, found.Results)
}

func selectRecordingMatch(facts RecordingFacts, candidates []Candidate) string {
	best, bestRank := "", 0
	for _, candidate := range candidates {
		rank := recordingMatchRank(facts, candidate)
		if rank <= bestRank {
			continue
		}
		if key := preview.SourceKey(candidate.Provider, candidate.SourceURL); key != "" {
			best, bestRank = key, rank
		}
	}
	return best
}

// recordingMatchRank is zero for any result that is not the same recording.
// The artist's own upload outranks a reupload; provider order settles ties.
func recordingMatchRank(facts RecordingFacts, candidate Candidate) int {
	// Titles often omit that a take is live or instrumental. Length is the only
	// fact that separates them, so an unmeasured recording never matches.
	if !candidate.Downloadable || facts.LengthMs <= 0 || candidate.DurationMs <= 0 {
		return 0
	}
	if delta := facts.LengthMs - candidate.DurationMs; delta > recordingMatchTolerance || delta < -recordingMatchTolerance {
		return 0
	}
	want := recordingTitle(facts.Title)
	title := recordingTitle(candidate.Title)
	artist := matchText(facts.Artists[0])
	prefixed := false
	if at := titleDivider.FindStringIndex(candidate.Title); at != nil && creditsArtist(candidate.Title[:at[0]], artist) {
		prefixed = recordingTitle(candidate.Title[at[1]:]) == want
	}
	if title != want && !prefixed {
		return 0
	}
	if creditsArtist(candidate.Artist, artist) || creditsArtist(candidate.Uploader, artist) {
		return 2
	}
	// Someone else's upload must name this artist in its title and no other in its credit.
	if prefixed && strings.TrimSpace(candidate.Artist) == "" {
		return 1
	}
	return 0
}

func creditsArtist(credit, artist string) bool {
	credit = channelSuffix.ReplaceAllString(strings.TrimSpace(credit), "")
	if matchText(credit) == artist {
		return true
	}
	for _, name := range artistDivider.Split(credit, -1) {
		if matchText(name) == artist {
			return true
		}
	}
	return false
}

func recordingTitle(title string) string {
	return matchText(featureCredit.ReplaceAllString(uploadSuffix.ReplaceAllString(title, ""), ""))
}

// matchText keeps letters, digits, combining marks, accidentals and pictographs,
// so C♯ is not C; other punctuation and spacing vary between catalogs.
func matchText(value string) string {
	var out strings.Builder
	for _, r := range norm.NFKC.String(strings.ToLower(value)) {
		if r == '♯' {
			r = '#'
		}
		if unicode.IsLetter(r) || unicode.IsDigit(r) || unicode.IsMark(r) || unicode.Is(unicode.So, r) || r == '#' {
			out.WriteRune(r)
		}
	}
	return out.String()
}
