package discovery

import (
	"context"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode/utf8"
)

const (
	// japaneseSearchBudget bounds the two extra searches, which run one after the
	// other. It leaves room inside DefaultSoundCloudTimeout.
	japaneseSearchBudget = 10 * time.Second

	japaneseHintResults = 10
	// One upload can carry an unrelated Japanese tag. Two that agree are evidence.
	minJapaneseTitles = 2
)

var (
	japaneseText = regexp.MustCompile(`[\p{Han}\p{Hiragana}\p{Katakana}ー々]+`)
	// Words that describe an upload and never name the song.
	japaneseLabel = regexp.MustCompile(`^(?:歌詞.*|公式.*|字幕.*|漢字|日本語|中日.*|和訳|高音質|作業用|主題歌|カラオケ|カバー|フル|ライブ|弾いてみた|歌ってみた|叩いてみた|踊ってみた|ローマ字|.*歌合戦)$`)
)

// romajiProvider adds results found by the Japanese title to a romaji search.
// SoundCloud matches only the text an uploader typed, so "natsuiro" misses 夏色.
// YouTube knows both spellings, so its titles supply the Japanese one.
type romajiProvider struct {
	Provider
	titles Provider
}

func newRomajiProvider(provider, titles Provider) *romajiProvider {
	return &romajiProvider{Provider: provider, titles: titles}
}

// Search returns at most limit results, because clients reject a larger page.
func (p *romajiProvider) Search(ctx context.Context, query string, limit int) ([]Candidate, error) {
	if !looksRomaji(queryWords(query)) {
		return p.Provider.Search(ctx, query, limit)
	}
	extra := make(chan []Candidate, 1)
	go func() {
		extraCtx, cancel := context.WithTimeout(ctx, japaneseSearchBudget)
		defer cancel()
		extra <- p.searchJapanese(extraCtx, query, limit)
	}()
	typed, err := p.Provider.Search(ctx, query, limit)
	japanese := <-extra
	if len(japanese) == 0 {
		return typed, err
	}
	merged := rankByQuery(query, interleave(typed, japanese))
	return merged[:min(limit, len(merged))], nil
}

// searchJapanese is best effort: any failure leaves the typed search as it was.
func (p *romajiProvider) searchJapanese(ctx context.Context, query string, limit int) []Candidate {
	hints, err := p.titles.Search(ctx, query, japaneseHintResults)
	if err != nil {
		return nil
	}
	japanese := japaneseQuery(query, hints)
	if japanese == "" {
		return nil
	}
	found, err := p.Provider.Search(ctx, japanese, limit)
	if err != nil {
		return nil
	}
	return found
}

// japaneseQuery picks the Japanese names that most of the results share: one for
// a one-word query, and up to two, such as a song and its artist, for a longer one.
func japaneseQuery(query string, results []Candidate) string {
	type name struct {
		text   string
		titles int
	}
	var names []name
	for _, result := range results {
		for _, text := range japaneseText.FindAllString(result.Title, -1) {
			if utf8.RuneCountInString(text) < 2 || japaneseLabel.MatchString(text) ||
				slices.ContainsFunc(names, func(n name) bool { return n.text == text }) {
				continue
			}
			titles := 0
			for _, other := range results {
				if strings.Contains(other.Title, text) {
					titles++
				}
			}
			if titles >= minJapaneseTitles {
				names = append(names, name{text, titles})
			}
		}
	}
	slices.SortStableFunc(names, func(a, b name) int { return b.titles - a.titles })
	var picked []string
	for _, n := range names {
		if len(picked) == min(2, len(queryWords(query))) {
			break
		}
		if !slices.ContainsFunc(picked, func(p string) bool { return strings.Contains(p, n.text) || strings.Contains(n.text, p) }) {
			picked = append(picked, n.text)
		}
	}
	return strings.Join(picked, " ")
}

// interleave alternates two result lists and drops repeated uploads.
func interleave(first, second []Candidate) []Candidate {
	out := make([]Candidate, 0, len(first)+len(second))
	seen := make(map[string]bool)
	add := func(items []Candidate, i int) {
		if i >= len(items) {
			return
		}
		key := firstNonEmpty(items[i].CandidateID, items[i].SourceURL)
		if key == "" || !seen[key] {
			seen[key] = true
			out = append(out, items[i])
		}
	}
	for i := range max(len(first), len(second)) {
		add(first, i)
		add(second, i)
	}
	return out
}
