package discovery

import (
	"cmp"
	"context"
	"errors"
	"regexp"
	"slices"
	"strings"
	"unicode"

	"golang.org/x/text/unicode/norm"

	"github.com/openmusicplayer/backend/internal/preview"
)

const (
	// One YouTube request reads this many rows from each of its two surfaces. Each
	// YouTube Music row costs a detail read, so stay under the shared slots.
	recordingUploadLimit = DefaultYouTubeMusicMetadataEnrichmentConcurrency - 1

	// A difference past both limits is probably another cut of the song.
	differentLengthMs      = 10_000
	differentLengthPercent = 10
)

// UploadFit says how well an upload answers for one recording.
type UploadFit string

const (
	FitLikely   UploadFit = "likely"   // Automatic matching accepts it.
	FitPossible UploadFit = "possible" // It names the song or the artist and its length is plausible.
	FitOther    UploadFit = "other"
)

// RecordingUpload is one provider upload compared with one recording. The title
// and uploader are the provider's own words, for the listener to judge.
type RecordingUpload struct {
	URL           string    `json:"url"`
	Provider      string    `json:"provider"`
	Title         string    `json:"title"`
	Uploader      string    `json:"uploader,omitempty"`
	DurationMs    int       `json:"durationMs,omitempty"`
	ThumbnailURL  string    `json:"thumbnailUrl,omitempty"`
	PreviewURL    string    `json:"previewUrl,omitempty"`
	Fit           UploadFit `json:"fit"`
	LengthDeltaMs *int      `json:"lengthDeltaMs,omitempty"`
	// VersionWord is in the upload's title but not the song's. Clients print it
	// beside the upload, so a word only the song has just sets Differs.
	VersionWord string `json:"versionWord,omitempty"`
	Differs     bool   `json:"differs"`
	Automatic   bool   `json:"automatic"`

	score int
}

// UploadProvider reports whether one provider answered.
type UploadProvider struct {
	Provider string `json:"provider"`
	Status   string `json:"status"` // "ok" or "failed"
}

// RecordingUploads is every upload found for one recording, best first.
type RecordingUploads struct {
	Providers []UploadProvider
	Uploads   []RecordingUpload
}

// Failed reports that no provider answered, which is not the same as no match.
func (r RecordingUploads) Failed() bool {
	return !slices.ContainsFunc(r.Providers, func(p UploadProvider) bool { return p.Status == ProviderStatusOK })
}

// UploadQuery is the search automatic matching makes for a recording.
func UploadQuery(facts RecordingFacts) string {
	if len(facts.Artists) == 0 {
		return strings.TrimSpace(facts.Title)
	}
	return strings.TrimSpace(facts.Artists[0] + " " + facts.Title)
}

// SearchUploads looks for uploads of one recording. An empty provider asks both.
// Automatic marks the upload the server would pick itself, which it can only
// know from its own query across both providers, or from link: the one upload
// MusicBrainz ties to this recording.
func (s *Service) SearchUploads(ctx context.Context, facts RecordingFacts, query, provider, link string) RecordingUploads {
	providers := []string{"youtube", "soundcloud"}
	if provider != "" {
		providers = []string{provider}
	}
	found := s.SearchSources(ctx, query, providers, recordingUploadLimit)
	result := RecordingUploads{Uploads: compareUploads(facts, link, found.Results)}
	for _, name := range providers {
		status := ProviderStatusFailed
		for _, summary := range found.Providers {
			if summary.Provider == name && summary.Status == ProviderStatusOK {
				status = ProviderStatusOK
			}
		}
		result.Providers = append(result.Providers, UploadProvider{Provider: name, Status: status})
	}
	if link == "" && provider == "" && query == UploadQuery(facts) && len(result.Uploads) > 0 {
		result.Uploads[0].Automatic = result.Uploads[0].Fit == FitLikely
	}
	return result
}

// ReadUpload describes the one upload behind a link the listener pasted.
func (s *Service) ReadUpload(ctx context.Context, facts RecordingFacts, provider, sourceURL, link string) RecordingUploads {
	result := RecordingUploads{Providers: []UploadProvider{{Provider: provider, Status: ProviderStatusFailed}}, Uploads: []RecordingUpload{}}
	reader := uploadReader(s.providers[provider])
	if reader == nil {
		return result
	}
	timeout := s.perProviderTimeout
	if provider == "soundcloud" {
		timeout = s.soundCloudTimeout
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	candidate, err := reader.readUpload(ctx, sourceURL)
	if err != nil {
		return result
	}
	// A short or shared link resolves to its own address. Keep what was read.
	if uploadKey(candidate) == "" {
		candidate.SourceURL = sourceURL
	}
	result.Uploads = compareUploads(facts, link, []Candidate{candidate})
	if len(result.Uploads) > 0 {
		result.Providers[0].Status = ProviderStatusOK
	}
	return result
}

// compareUploads labels and orders provider results. It drops only results that
// are not one upload, such as a channel, and repeats of the same upload.
func compareUploads(facts RecordingFacts, link string, candidates []Candidate) []RecordingUpload {
	searchable := automaticallyMatchable(facts)
	uploads := []RecordingUpload{}
	at := make(map[string]int)
	ruledOut := make(map[string]bool)
	for _, candidate := range candidates {
		key := uploadKey(candidate)
		if key == "" {
			continue
		}
		upload := describeUpload(facts, candidate, key)
		rank := 0
		if searchable {
			rank = recordingMatchRank(facts, candidate)
		}
		// Two search surfaces can title one upload differently. If either shows
		// another take, it is not a match.
		ruledOut[key] = ruledOut[key] || rank == 0
		if rank > 0 {
			upload.Fit, upload.score = FitLikely, 100+rank
		}
		if link != "" && key == link {
			upload.Fit, upload.score, upload.Automatic = FitLikely, 200, true
		}
		if previous, repeated := at[key]; repeated {
			if upload.score > uploads[previous].score {
				uploads[previous] = upload
			}
			continue
		}
		at[key] = len(uploads)
		uploads = append(uploads, upload)
	}
	for i := range uploads {
		if uploads[i].Fit == FitLikely && !uploads[i].Automatic && ruledOut[uploads[i].URL] {
			uploads[i].Fit, uploads[i].score = FitPossible, 7
		}
	}
	slices.SortStableFunc(uploads, func(a, b RecordingUpload) int {
		return cmp.Or(cmp.Compare(fitOrder(a.Fit), fitOrder(b.Fit)), cmp.Compare(b.score, a.score))
	})
	return uploads
}

func fitOrder(fit UploadFit) int {
	return slices.Index([]UploadFit{FitLikely, FitPossible, FitOther}, fit)
}

// automaticallyMatchable holds the limits FindRecordingSources puts on a
// recording before it compares any upload.
func automaticallyMatchable(facts RecordingFacts) bool {
	return facts.Version == "" && facts.LengthMs > 0 && len(facts.Artists) > 0 && matchText(facts.Artists[0]) != "" &&
		recordingTitle(facts.Title, creditedNames(facts.Artists)) != "" && !versionLabel.MatchString(norm.NFKC.String(facts.Title))
}

func uploadKey(candidate Candidate) string {
	key := preview.SourceKey(candidate.Provider, candidate.SourceURL)
	if canonical, ok := canonicalEvidenceURL(key); ok {
		return canonical
	}
	return key
}

func describeUpload(facts RecordingFacts, candidate Candidate, key string) RecordingUpload {
	upload := RecordingUpload{
		URL: key, Provider: candidate.Provider, PreviewURL: preview.SourceKey(candidate.Provider, key),
		Title: uploadText(candidate.Title), Uploader: uploadText(cmp.Or(candidate.Uploader, candidate.Artist)),
		DurationMs: max(candidate.DurationMs, 0), Fit: FitOther,
	}
	if strings.HasPrefix(candidate.ThumbnailURL, "https://") {
		upload.ThumbnailURL = candidate.ThumbnailURL
	}
	plausible := true
	if facts.LengthMs > 0 && upload.DurationMs > 0 {
		delta := upload.DurationMs - facts.LengthMs
		upload.LengthDeltaMs = &delta
		plausible = max(delta, -delta) <= max(differentLengthMs, facts.LengthMs*differentLengthPercent/100)
	}
	ours, theirs := versionLabels(facts.Title+" "+facts.Version), versionLabels(candidate.Title)
	upload.VersionWord = firstMissing(theirs, ours)
	upload.Differs = !plausible || upload.VersionWord != "" || firstMissing(ours, theirs) != ""

	title := namesText(candidate.Title, facts.Title)
	artist := slices.ContainsFunc(facts.Artists, func(name string) bool {
		return namesText(candidate.Title, name) || namesText(candidate.Artist, name) || namesText(candidate.Uploader, name)
	})
	if plausible && (title || artist) {
		upload.Fit = FitPossible
	}
	for _, sign := range []struct {
		holds  bool
		weight int
	}{{title, 4}, {artist, 2}, {!upload.Differs, 1}} {
		if sign.holds {
			upload.score += sign.weight
		}
	}
	return upload
}

// uploadText keeps the provider's words but not control characters.
func uploadText(value string) string {
	value = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return ' '
		}
		return r
	}, strings.ToValidUTF8(value, ""))
	runes := []rune(strings.TrimSpace(value))
	return string(runes[:min(len(runes), 300)])
}

// namesText reports that text contains name as whole words, or anywhere in
// scripts that do not put spaces between words.
func namesText(text, name string) bool {
	want := wordsOf(name)
	if want == "" {
		return false
	}
	if strings.Contains(" "+wordsOf(text)+" ", " "+want+" ") {
		return true
	}
	unspaced := strings.ContainsFunc(want, func(r rune) bool {
		return unicode.In(r, unicode.Han, unicode.Hangul, unicode.Hiragana, unicode.Katakana)
	})
	return unspaced && strings.Contains(matchText(text), matchText(name))
}

func wordsOf(value string) string {
	return strings.Join(strings.FieldsFunc(norm.NFKC.String(strings.ToLower(value)), func(r rune) bool {
		return matchText(string(r)) == ""
	}), " ")
}

// versionWords name another performance or cut. Longer phrases come first.
// "Original mix" is the song itself.
var versionWords = regexp.MustCompile(`(?i)\b(?:original mix|dance practice|dance cover|mr removed|sped up|speed up|bass boosted|radio edit|` +
	`instrumental|inst|acoustic|karaoke|nightcore|slowed|reverb|remix|mashup|medley|mix|live|cover|demo|extended|edit|reprise|acapella|a cappella|` +
	`choreography|performance|fancam|reaction|teaser|trailer|preview|snippet|loop|1 hour|8d)\b|라이브|커버|직캠|안무|노래방|ライブ|カバー|カラオケ|翻唱|现场|現場|伴奏`)

func versionLabels(title string) []string {
	return slices.DeleteFunc(versionWords.FindAllString(strings.ToLower(norm.NFKC.String(title)), -1), func(word string) bool {
		return word == "original mix"
	})
}

// firstMissing returns the first word that is not among known.
func firstMissing(words, known []string) string {
	for _, word := range words {
		if !slices.Contains(known, word) {
			return word
		}
	}
	return ""
}

// linkReader is a provider that can describe one upload by its address.
type linkReader interface {
	readUpload(ctx context.Context, sourceURL string) (Candidate, error)
}

func uploadReader(provider Provider) linkReader {
	switch p := provider.(type) {
	case *combinedProvider:
		for _, surface := range p.providers {
			if reader := uploadReader(surface); reader != nil {
				return reader
			}
		}
	case *romajiProvider:
		return uploadReader(p.Provider)
	case linkReader:
		return p
	}
	return nil
}

func (p *YTDLPProvider) readUpload(ctx context.Context, sourceURL string) (Candidate, error) {
	out, err := p.runCommand(ctx, p.metadataCommandArgs(sourceURL))
	if err != nil {
		return Candidate{}, err
	}
	found := p.candidatesFromOutput(string(out), 1)
	if len(found) == 0 {
		return Candidate{}, errors.New("yt-dlp returned no upload")
	}
	return found[0], nil
}
