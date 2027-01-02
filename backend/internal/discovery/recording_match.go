package discovery

import (
	"context"
	"regexp"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"

	"golang.org/x/text/unicode/norm"

	"github.com/openmusicplayer/backend/internal/download"
	"github.com/openmusicplayer/backend/internal/preview"
)

const (
	// Each YouTube Music row costs a detail read. Stay under its shared slots so
	// one tap reads them together instead of queueing a second round.
	recordingMatchLimit     = 4
	recordingMatchTolerance = download.RecordingLengthToleranceMs
	// Two YouTube surfaces and one SoundCloud search. Do not ask for more
	// results to replace duplicates or misses.
	maxRecordingCandidates = 3 * recordingMatchLimit
)

var (
	versionLabel = regexp.MustCompile(`(?i)(?:\s+[-–—|]\s+|[(\[【])[^()\[\]】]*\b(?:edit|version|remaster(?:ed)?|live|cover|remix|mix|instrumental|acoustic|karaoke|demo|alternate|dub|mono|stereo|clean|explicit|sped up|slowed|nightcore|reprise|take)\b`)
	// These describe the upload, not the performance. Any other suffix, such as
	// Live, Sped Up or a remix credit, stays in the title and prevents a match.
	uploadSuffix  = regexp.MustCompile(`(?i)\s*[(\[]\s*(?:official\s+)?(?:music\s+video|lyrics?\s+video|video|audio|visuali[sz]er|lyrics?|m/?v|hd|hq|4k)\s*[)\]]`)
	guestCredit   = regexp.MustCompile(`(?i)\s*[(\[]\s*(?:feat|ft|featuring)\b\.?([^()\[\]]*)[)\]]|\s+(?:feat|ft|featuring)\b\.?\s([^()\[\]]*)`)
	channelSuffix = regexp.MustCompile(`(?i)(?:\s+-\s+topic|vevo)$`)
	titleDivider  = regexp.MustCompile(`\s+[-–—|]\s+`)
	artistDivider = regexp.MustCompile(`(?i)\s*(?:,|&|;|/|\s+x\s+|\s+and\s+|\s+(?:feat|ft|featuring)\b\.?)\s*`)
)

// RecordingFacts are the credited facts of one catalog recording.
type RecordingFacts struct {
	Title    string
	Artists  []string
	LengthMs int
	Version  string // Nonempty disambiguation requires a direct MusicBrainz link.
}

// RecordingMatch is public display evidence. No provider payload, thumbnail,
// credentials, player or acquisition capability survives this projection.
type RecordingMatch struct {
	URL, Title, Uploader string
	DurationMs           int
}

func recordingLabel(value string) string {
	if !utf8.ValidString(value) || strings.ContainsFunc(value, unicode.IsControl) {
		return ""
	}
	return sanitizeBoundedField(value, 256)
}

// FindRecordingSources returns public candidates, never playback or save grants.
// A version note or a labeled take requires an explicit link, not a title guess.
func (s *Service) FindRecordingSources(ctx context.Context, facts RecordingFacts) (matches []RecordingMatch, partial bool) {
	if facts.Version != "" || facts.LengthMs <= 0 || len(facts.Artists) == 0 || len(facts.Artists) > 128 || len(facts.Title) > 2048 {
		return nil, false
	}
	for _, name := range facts.Artists {
		if len(name) > 2048 {
			return nil, false
		}
	}
	query := facts.Artists[0] + " " + facts.Title
	if len(query) > 512 || !utf8.ValidString(query) || strings.ContainsFunc(query, unicode.IsControl) || unsafeURLTextPattern.MatchString(query) ||
		matchText(facts.Artists[0]) == "" || recordingTitle(facts.Title, creditedNames(facts.Artists)) == "" || versionLabel.MatchString(norm.NFKC.String(facts.Title)) {
		return nil, false
	}
	providers := slices.DeleteFunc(s.normalizeRequestedProviders(nil), func(name string) bool {
		return name != "youtube" && name != "soundcloud"
	})
	if len(providers) == 0 || ctx.Err() != nil {
		return nil, true
	}
	found := s.SearchSources(ctx, query, providers, recordingMatchLimit)
	partial = ctx.Err() != nil || found.partial

	// Keep the existing exact preview-key checks, then collapse Music and
	// ordinary YouTube aliases to the same public watch link as MusicBrainz.
	var urls []string
	ranks := make(map[string]int)
	evidence := make(map[string]RecordingMatch)
	for _, candidate := range found.Results[:min(len(found.Results), maxRecordingCandidates)] {
		key, ok := canonicalEvidenceURL(preview.SourceKey(candidate.Provider, candidate.SourceURL))
		if !ok {
			continue
		}
		if candidate.Provider == "youtube" && candidate.SourceID != "" && strings.TrimPrefix(key, "https://www.youtube.com/watch?v=") != candidate.SourceID {
			continue
		}
		rank := recordingMatchRank(facts, candidate)
		previous, exists := ranks[key]
		if rank > previous {
			evidence[key] = RecordingMatch{URL: key, Title: recordingLabel(candidate.Title), Uploader: recordingLabel(candidate.Uploader), DurationMs: candidate.DurationMs}
		}
		if !exists {
			urls = append(urls, key)
		} else if previous == 0 || rank == 0 {
			rank = 0 // Conflicting evidence for one upload rules it out on both surfaces.
		} else {
			rank = max(previous, rank)
		}
		ranks[key] = rank
	}
	urls = slices.DeleteFunc(urls, func(key string) bool { return ranks[key] == 0 })
	slices.SortStableFunc(urls, func(a, b string) int { return ranks[b] - ranks[a] })
	for _, key := range urls {
		matches = append(matches, evidence[key])
	}
	return matches, partial
}

// FindRecordingSource searches providers for one catalog recording and returns
// its canonical source key, or "" when no result carries the same artist, title
// and length. A near miss is not returned: it may be a cover or another version.
// Nor is an upload that is copy protected, or that nobody could check.
// The search returns what it has when ctx ends.
func (s *Service) FindRecordingSource(ctx context.Context, facts RecordingFacts) string {
	if facts.Version != "" || matchText(facts.Title) == "" || facts.LengthMs <= 0 || len(facts.Artists) == 0 || matchText(facts.Artists[0]) == "" {
		return ""
	}
	found, known := s.searchUploads(ctx, facts.Artists[0]+" "+facts.Title, s.normalizeRequestedProviders(nil), recordingMatchLimit, func(candidate Candidate) bool {
		return recordingMatchRank(facts, candidate) > 0
	})
	return selectRecordingMatch(facts, slices.DeleteFunc(found.Results, func(candidate Candidate) bool {
		return !known.open(uploadAddress(candidate))
	}))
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
	names := creditedNames(facts.Artists)
	artist := matchText(facts.Artists[0])
	matched, prefixed := titleMatches(facts, candidate.Title, artist, names)
	if !matched {
		return 0
	}
	// One video can carry a second title from another search surface, and only
	// that one may say which version it is.
	for _, field := range []string{"duplicateSurfaceTitle", "track"} {
		if other := metadataStringValue(candidate.Metadata, field); other != "" {
			if same, _ := titleMatches(facts, other, artist, names); !same {
				return 0
			}
		}
	}
	if credit := strings.TrimSpace(candidate.Artist); credit != "" && !creditsOnly(channelSuffix.ReplaceAllString(credit, ""), names) {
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

// titleMatches accepts the recording's own title, alone or after its artist.
// prefixed reports that the artist was named.
func titleMatches(facts RecordingFacts, title, artist string, names map[string]bool) (matched, prefixed bool) {
	want := recordingTitle(facts.Title, names)
	if want == "" {
		return false, false
	}
	title = norm.NFKC.String(title)
	if at := titleDivider.FindStringIndex(title); at != nil {
		credit := title[:at[0]]
		if creditsArtist(credit, artist) && creditsOnly(credit, names) && recordingTitle(title[at[1]:], names) == want {
			return true, true
		}
	}
	return recordingTitle(title, names) == want, false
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

// creditedNames also holds the parts of names such as "Tyler, The Creator",
// because a joined credit is split at the same dividers.
func creditedNames(artists []string) map[string]bool {
	names := make(map[string]bool)
	for _, artist := range artists {
		for _, name := range append(artistDivider.Split(artist, -1), artist) {
			if name = matchText(name); name != "" {
				names[name] = true
			}
		}
	}
	return names
}

// creditsOnly is false when a credit holds anything but the recording's own
// artists, such as the version label in "Such Instrumental".
func creditsOnly(credit string, names map[string]bool) bool {
	if names[matchText(credit)] {
		return true
	}
	for _, name := range artistDivider.Split(credit, -1) {
		if !names[matchText(name)] {
			return false
		}
	}
	return true
}

// recordingTitle drops upload labels and guest credits the catalog confirms.
// An unconfirmed credit stays in the title, so it can only prevent a match.
func recordingTitle(title string, names map[string]bool) string {
	title = uploadSuffix.ReplaceAllString(norm.NFKC.String(title), "")
	return matchText(guestCredit.ReplaceAllStringFunc(title, func(credit string) string {
		parts := guestCredit.FindStringSubmatch(credit)
		guests, rest := parts[1]+parts[2], ""
		if at := titleDivider.FindStringIndex(guests); at != nil {
			guests, rest = guests[:at[0]], guests[at[0]:]
		}
		if creditsOnly(strings.TrimSpace(guests), names) {
			return rest
		}
		return credit
	}))
}

// matchText keeps letters, digits, combining marks, accidentals and pictographs,
// so C♯ is not C; other punctuation and spacing vary between catalogs.
func matchText(value string) string {
	var out strings.Builder
	for _, r := range norm.NFKC.String(strings.ToLower(value)) {
		if r == '♯' {
			r = '#'
		}
		if unicode.IsLetter(r) || unicode.IsNumber(r) || unicode.IsMark(r) || unicode.Is(unicode.So, r) || r == '#' {
			out.WriteRune(r)
		}
	}
	return out.String()
}
