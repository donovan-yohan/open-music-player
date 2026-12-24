package discovery

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"log"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/openmusicplayer/backend/internal/matcher"
	"github.com/openmusicplayer/backend/internal/textfold"
)

const (
	// originalTitleKey keeps the provider's own title beside a cleaned one.
	originalTitleKey = "originalTitle"

	titleCacheTTL        = 90 * 24 * time.Hour
	maxTitleQuestions    = 16
	titleQuestionWorkers = 8
)

// TitleQuestion asks which side of an upload title names the artist.
type TitleQuestion struct {
	Title    string
	Uploader string
	First    string
	Second   string
}

// TitleJudge answers the titles that free evidence cannot settle. ok is false
// when it has no confident answer.
type TitleJudge interface {
	ArtistSecond(ctx context.Context, question TitleQuestion) (second, ok bool, err error)
}

// TitleCache remembers judged titles so each upload is paid for once.
type TitleCache interface {
	Get(ctx context.Context, key string) (string, bool)
	Set(ctx context.Context, key, value string, ttl time.Duration) error
}

var (
	titleNoise    = regexp.MustCompile(`(?i)\s*[(\[]\s*(?:official\s+(?:audio|visuali[sz]er|lyrics?(?:\s+video)?)|visuali[sz]er|audio|lyrics?(?:\s+video)?|hd|hq|4k|1080p|720p|free\s+(?:dl|download))\s*[)\]]`)
	labelBrackets = regexp.MustCompile(`\s*\[[^\[\]]*\|[^\[\]]*\]`)
	reuseNotice   = regexp.MustCompile(`(?i)\b(?:copyright free|no copyright)\b`)
)

// tidyTitle drops upload packaging such as "[HD]" or the uploader's own name.
// It keeps anything that could say which recording this is, such as "(Slowed)"
// or the name of a TV show.
func tidyTitle(title, uploader string) string {
	channel := " " + textfold.Words(uploader) + " "
	packaging := func(section string) bool {
		words := textfold.Words(section)
		return reuseNotice.MatchString(section) || (words != "" && strings.Contains(channel, " "+words+" "))
	}
	tidy := titleNoise.ReplaceAllString(title, "")
	tidy = labelBrackets.ReplaceAllStringFunc(tidy, func(label string) string {
		if !matcher.IsVersionLabel(label) && slices.ContainsFunc(strings.Split(strings.Trim(label, " []"), "|"), packaging) {
			return ""
		}
		return label
	})
	sections := strings.Split(tidy, "|")
	kept := sections[:1]
	for _, section := range sections[1:] {
		inBracket := strings.LastIndex(kept[len(kept)-1], "[") > strings.LastIndex(kept[len(kept)-1], "]")
		if inBracket || !packaging(section) {
			kept = append(kept, section)
		}
	}
	tidy = strings.Join(strings.Fields(strings.Join(kept, "|")), " ")
	if textfold.Words(tidy) == "" {
		return title
	}
	return tidy
}

type splitTitle struct {
	index int
	sides matcher.TitleSides
}

// cleanTitles rewrites "Artist - Song" and "Song - Artist" uploads into their
// own fields. A title nothing can settle keeps its original order.
func (s *Service) cleanTitles(ctx context.Context, candidates []Candidate) []Candidate {
	cleaned := make([]Candidate, len(candidates))
	copy(cleaned, candidates)

	// Rows with their own evidence settle first, so that they vote for the order
	// they proved and not for the usual one.
	votes := make(map[string]int) // positive: seen as an artist; negative: seen as a song
	vote := func(artist, song string, weight int) {
		votes[matcher.NameKey(artist)] += weight
		votes[matcher.NameKey(song)] -= weight
	}
	var open, unsettled []splitTitle
	for i := range cleaned {
		candidate := &cleaned[i]
		sides, ok := matcher.SplitTitle(tidyTitle(candidate.Title, candidate.Uploader))
		switch {
		case candidate.Artist != "":
			// The provider already named the artist, so only remove a repeat of it.
			artist := candidate.Artist
			first, second := matcher.SameName(artist, sides.First), matcher.SameName(artist, sides.Second)
			if ok && first != second {
				applyTitle(candidate, sides, second)
				candidate.Artist = artist
			}
			vote(candidate.Artist, candidate.Title, 2)
		case !ok || metadataStringValue(candidate.Metadata, "discoverySurface") == "youtube_music_songs":
			// YouTube Music titles never name the artist. A dash there joins the
			// same title in two languages.
		default:
			first, second := matcher.SameName(candidate.Uploader, sides.First), matcher.SameName(candidate.Uploader, sides.Second)
			if first != second {
				applyTitle(candidate, sides, second)
				vote(candidate.Artist, candidate.Title, 2)
				continue
			}
			vote(sides.First, sides.Second, 1)
			open = append(open, splitTitle{i, sides})
		}
	}
	for _, item := range open {
		// Compare how the rest of the page uses each side, without this row's own vote.
		lead := (votes[matcher.NameKey(item.sides.First)] - 1) - (votes[matcher.NameKey(item.sides.Second)] + 1)
		if lead >= 2 || lead <= -2 {
			applyTitle(&cleaned[item.index], item.sides, lead < 0)
			continue
		}
		unsettled = append(unsettled, item)
	}
	s.judgeTitles(ctx, cleaned, unsettled)

	for i := range cleaned {
		if _, done := cleaned[i].Metadata[originalTitleKey]; !done {
			setTitle(&cleaned[i], tidyTitle(cleaned[i].Title, cleaned[i].Uploader))
		}
	}
	return cleaned
}

func applyTitle(candidate *Candidate, sides matcher.TitleSides, artistSecond bool) {
	artist, song := sides.Names(artistSecond)
	setTitle(candidate, song)
	candidate.Artist = artist
}

func setTitle(candidate *Candidate, title string) {
	if title == candidate.Title {
		return
	}
	metadata := make(map[string]interface{}, len(candidate.Metadata)+1)
	for key, value := range candidate.Metadata {
		metadata[key] = value
	}
	metadata[originalTitleKey] = candidate.Title
	candidate.Metadata = metadata
	candidate.Title = title
}

// judgeTitles asks the optional model about titles the page could not settle.
// It never fails a search: a slow or broken model leaves the title as uploaded.
func (s *Service) judgeTitles(ctx context.Context, candidates []Candidate, items []splitTitle) {
	if s.titleJudge == nil || len(items) == 0 {
		return
	}
	if len(items) > maxTitleQuestions {
		items = items[:maxTitleQuestions]
	}
	started := time.Now()
	judgeCtx, cancel := context.WithTimeout(ctx, s.titleJudgeTimeout)
	defer cancel()

	type answer struct {
		second, ok, cached bool
		err                error
	}
	answers := make([]answer, len(items))
	slots := make(chan struct{}, titleQuestionWorkers)
	var wg sync.WaitGroup
	for i, item := range items {
		wg.Add(1)
		go func() {
			defer wg.Done()
			slots <- struct{}{}
			defer func() { <-slots }()
			candidate := candidates[item.index]
			question := TitleQuestion{Title: candidate.Title, Uploader: candidate.Uploader, First: item.sides.First, Second: item.sides.Second}
			key := titleCacheKey(question)
			if s.titleCache != nil {
				if value, hit := s.titleCache.Get(judgeCtx, key); hit {
					answers[i] = answer{second: value == "second", ok: value == "first" || value == "second", cached: true}
					return
				}
			}
			second, ok, err := s.titleJudge.ArtistSecond(judgeCtx, question)
			answers[i] = answer{second: second, ok: ok, err: err}
			if err != nil || s.titleCache == nil {
				return
			}
			value := "unsure"
			if ok && second {
				value = "second"
			} else if ok {
				value = "first"
			}
			_ = s.titleCache.Set(judgeCtx, key, value, titleCacheTTL)
		}()
	}
	wg.Wait()

	var cached, failed int
	var lastErr error
	for i, item := range items {
		if answers[i].cached {
			cached++
		}
		if answers[i].err != nil {
			failed++
			lastErr = answers[i].err
		}
		if answers[i].ok {
			applyTitle(&candidates[item.index], item.sides, answers[i].second)
		}
	}
	log.Printf("discovery: title model asked=%d cached=%d failed=%d elapsed_ms=%d", len(items)-cached, cached, failed, time.Since(started).Milliseconds())
	if lastErr != nil {
		log.Printf("discovery: title model error: %v", lastErr)
	}
}

func titleCacheKey(question TitleQuestion) string {
	sum := sha256.Sum256([]byte(question.Title + "\x00" + question.Uploader))
	return "discovery:title-side:v1:" + hex.EncodeToString(sum[:])
}
