package discovery

import (
	"context"
	"errors"
	"slices"
	"sync"
	"testing"
)

// queryProvider answers each query with its own results and records the calls.
type queryProvider struct {
	name    string
	results map[string][]string
	fail    map[string]bool
	mu      sync.Mutex
	asked   []string
}

func (p *queryProvider) Name() string { return p.name }
func (p *queryProvider) Search(_ context.Context, query string, limit int) ([]Candidate, error) {
	p.mu.Lock()
	p.asked = append(p.asked, query)
	p.mu.Unlock()
	if p.fail[query] {
		return nil, errors.New("down")
	}
	var items []Candidate
	for _, title := range p.results[query] {
		items = append(items, Candidate{CandidateID: p.name + title, Provider: p.name, Title: title})
	}
	return items[:min(limit, len(items))], nil
}

func titlesOf(items []Candidate) []string {
	var out []string
	for _, item := range items {
		out = append(out, item.Title)
	}
	return out
}

func TestJapaneseQuery(t *testing.T) {
	for _, tc := range []struct {
		query  string
		titles []string
		want   string
	}{
		{"senbonzakura", []string{"「MV」千本桜 feat. 初音ミク", "和楽器バンド / 千本桜", "初音ミク 千本桜"}, "千本桜"},
		{"natsuiro yuzu", []string{"ゆず『夏色』MUSIC VIDEO", "Yuzu Natsuiro 夏色ゆずローマ字", "夏色 - ゆず（フル）"}, "ゆず 夏色"},
		{"gurenge lisa", []string{"LiSA - Gurenge [漢字 Lyrics]", "LiSA『紅蓮華』", "LiSA - Gurenge (紅蓮華)"}, "紅蓮華"},
		{"odoriko vaundy", []string{"Vaundy「踊り子」紅白歌合戦", "踊り子 / Vaundy", "Vaundy 紅白歌合戦"}, "踊り子"},
		{"yoru ni kakeru", []string{"夜に駆ける 歌詞付き", "夜に駆ける (Slowed) 歌詞付き"}, "夜に駆ける"},
		{"banana pancakes", []string{"Banana Pancakes", "Banana Pancakes 日本語"}, ""},
		{"banana pancakes", []string{"Banana Pancakes", "バナナ Pancakes"}, ""},
	} {
		var items []Candidate
		for _, title := range tc.titles {
			items = append(items, Candidate{Title: title})
		}
		if got := japaneseQuery(tc.query, items); got != tc.want {
			t.Errorf("japaneseQuery(%q) = %q, want %q", tc.query, got, tc.want)
		}
	}
}

func TestRomajiProvider(t *testing.T) {
	youtube := map[string][]string{"senbonzakura": {"千本桜 MV", "千本桜 / 和楽器バンド"}, "banana pancakes": {"Banana Pancakes"}}
	soundcloud := map[string][]string{
		"senbonzakura":     {"Senbonzakura", "Я не хочу", "Senbonzakura (Violin)", "千本桜 Senbonzakura"},
		"千本桜":              {"千本桜 Senbonzakura", "『初音ミク』千本桜", "千本桜 Ado"},
		"banana pancakes":  {"Banana Pancakes"},
		"radiant memories": {"Radiant Memories"},
	}
	for _, tc := range []struct {
		name, query       string
		limit             int
		typedDown, ytDown bool
		japaneseDown      bool
		want, asked       []string
	}{
		{name: "adds the Japanese title", query: "senbonzakura", limit: 12,
			want:  []string{"Senbonzakura", "千本桜 Senbonzakura", "『初音ミク』千本桜", "Senbonzakura (Violin)", "千本桜 Ado", "Я не хочу"},
			asked: []string{"senbonzakura", "千本桜"}},
		{name: "never exceeds the limit", query: "senbonzakura", limit: 4,
			want:  []string{"Senbonzakura", "千本桜 Senbonzakura", "『初音ミク』千本桜", "Senbonzakura (Violin)"},
			asked: []string{"senbonzakura", "千本桜"}},
		{name: "typed search down", query: "senbonzakura", limit: 12, typedDown: true,
			want: []string{"千本桜 Senbonzakura", "『初音ミク』千本桜", "千本桜 Ado"}, asked: []string{"senbonzakura", "千本桜"}},
		{name: "YouTube down", query: "senbonzakura", limit: 12, ytDown: true, want: soundcloud["senbonzakura"], asked: []string{"senbonzakura"}},
		{name: "Japanese search down", query: "senbonzakura", limit: 12, japaneseDown: true, want: soundcloud["senbonzakura"], asked: []string{"senbonzakura", "千本桜"}},
		{name: "no Japanese title", query: "banana pancakes", limit: 12, want: []string{"Banana Pancakes"}, asked: []string{"banana pancakes"}},
		{name: "not romaji", query: "radiant memories", limit: 12, want: []string{"Radiant Memories"}, asked: []string{"radiant memories"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			sc := &queryProvider{name: "soundcloud", results: soundcloud, fail: map[string]bool{tc.query: tc.typedDown, "千本桜": tc.japaneseDown}}
			yt := &queryProvider{name: "youtube", results: youtube, fail: map[string]bool{tc.query: tc.ytDown}}
			got, err := newRomajiProvider(sc, yt).Search(t.Context(), tc.query, tc.limit)
			if err != nil || !slices.Equal(titlesOf(got), tc.want) {
				t.Errorf("got %q, %v; want %q", titlesOf(got), err, tc.want)
			}
			slices.Sort(sc.asked)
			if !slices.Equal(sc.asked, tc.asked) {
				t.Errorf("searched %q, want %q", sc.asked, tc.asked)
			}
			if tc.name == "not romaji" && len(yt.asked) != 0 {
				t.Error("an ordinary query paid for the extra lookup")
			}
		})
	}
	failing := &queryProvider{name: "soundcloud", fail: map[string]bool{"senbonzakura": true, "千本桜": true}}
	if _, err := newRomajiProvider(failing, &queryProvider{name: "youtube", results: youtube}).Search(t.Context(), "senbonzakura", 5); err == nil {
		t.Error("a full outage must still be reported")
	}
}
