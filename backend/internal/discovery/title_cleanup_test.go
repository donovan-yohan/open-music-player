package discovery

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"slices"
	"sync"
	"testing"
	"time"
)

type fakeTitleJudge struct {
	mu     sync.Mutex
	asked  []string
	second bool
	ok     bool
	err    error
	wait   time.Duration
}

func (j *fakeTitleJudge) ArtistSecond(ctx context.Context, question TitleQuestion) (bool, bool, error) {
	j.mu.Lock()
	j.asked = append(j.asked, question.Title)
	j.mu.Unlock()
	if j.wait > 0 {
		select {
		case <-ctx.Done():
			return false, false, ctx.Err()
		case <-time.After(j.wait):
		}
	}
	return j.second, j.ok, j.err
}

type fakeTitleCache struct {
	mu     sync.Mutex
	values map[string]string
}

func (c *fakeTitleCache) Get(_ context.Context, key string) (string, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	value, ok := c.values[key]
	return value, ok
}

func (c *fakeTitleCache) Set(_ context.Context, key, value string, _ time.Duration) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.values[key] = value
	return nil
}

func upload(title, uploader string) Candidate {
	return Candidate{Title: title, Uploader: uploader, Metadata: map[string]interface{}{"kept": true}}
}

func TestCleanTitlesUsesFreeEvidenceFirst(t *testing.T) {
	judge := &fakeTitleJudge{second: true, ok: true}
	service := NewService(ServiceConfig{TitleJudge: judge})
	input := []Candidate{
		upload("TANUKI - Radiant Memories", "Artzie Music"),
		upload("TANUKI - Radiant Memories [HD]", "Banzai Music"),
		upload("TANUKI - Radiant Memories", "roninjet"),
		upload("Radiant Memories - TANUKI (Slowed)", "Lilith"),
		upload("Runner - Alex G", "Alex G - Topic"),
		upload("BOY SODA - Favor | BOY SODA", "BOY SODA"),
		upload("Clash - MrSocks", "somebody"),
		upload("Song With No Divider", "somebody"),
	}
	got := service.cleanTitles(t.Context(), input)
	want := [][2]string{
		{"TANUKI", "Radiant Memories"}, {"TANUKI", "Radiant Memories"}, {"TANUKI", "Radiant Memories"},
		{"TANUKI", "Radiant Memories (Slowed)"}, {"Alex G", "Runner"}, {"BOY SODA", "Favor"},
		{"MrSocks", "Clash"}, {"", "Song With No Divider"},
	}
	for i, row := range got {
		if row.Artist != want[i][0] || row.Title != want[i][1] {
			t.Errorf("row %d = %q / %q, want %q / %q", i, row.Artist, row.Title, want[i][0], want[i][1])
		}
		if row.Title != input[i].Title && row.Metadata[originalTitleKey] != input[i].Title {
			t.Errorf("row %d lost the provider title: %v", i, row.Metadata)
		}
		if row.Metadata["kept"] != true || input[i].Metadata[originalTitleKey] != nil {
			t.Errorf("row %d: metadata was dropped or the input was changed", i)
		}
	}
	if !slices.Equal(judge.asked, []string{"Clash - MrSocks"}) {
		t.Fatalf("model was asked about %q, want only the unsettled title", judge.asked)
	}
}

func TestCleanTitlesVotesForProvenOrder(t *testing.T) {
	service := NewService(ServiceConfig{})
	for _, row := range service.cleanTitles(t.Context(), []Candidate{
		upload("Runner - Alex G", "Alex G"), upload("Runner - Alex G", "someone"),
	}) {
		if row.Artist != "Alex G" || row.Title != "Runner" {
			t.Errorf("got %q / %q", row.Artist, row.Title)
		}
	}
}

func TestCleanTitlesReadsArtistBeforeVideoLabel(t *testing.T) {
	service := NewService(ServiceConfig{})
	got := service.cleanTitles(t.Context(), []Candidate{
		upload("廻廻奇譚 - Eve MV", "Eve"), upload("廻廻奇譚 - Eve MV(Live Film ver)", "Eve"),
	})
	if got[0].Artist != "Eve" || got[0].Title != "廻廻奇譚" || got[1].Artist != "Eve" || got[1].Title != "廻廻奇譚 (Live Film ver)" {
		t.Errorf("got %q / %q and %q / %q", got[0].Artist, got[0].Title, got[1].Artist, got[1].Title)
	}
}

func TestCleanTitlesKeepsProviderArtist(t *testing.T) {
	service := NewService(ServiceConfig{})
	got := service.cleanTitles(t.Context(), []Candidate{
		{Title: "夜に駆ける - Yoru ni Kakeru", Artist: "YOASOBI"},
		{Title: "Radiant Memories - TANUKI", Artist: "Tanuki"},
		{Title: "真夜中のドア - Mayonaka no Door", Metadata: map[string]interface{}{"discoverySurface": "youtube_music_songs"}},
	})
	if got[2].Artist != "" || got[2].Title != "真夜中のドア - Mayonaka no Door" {
		t.Errorf("bilingual music title was split: %+v", got[2])
	}
	if got[0].Artist != "YOASOBI" || got[0].Title != "夜に駆ける - Yoru ni Kakeru" {
		t.Errorf("bilingual title changed: %+v", got[0])
	}
	if got[1].Artist != "Tanuki" || got[1].Title != "Radiant Memories" {
		t.Errorf("repeated artist stayed: %+v", got[1])
	}
}

func TestCleanTitlesModelFailureKeepsUploadedTitle(t *testing.T) {
	for name, judge := range map[string]*fakeTitleJudge{
		"error":  {err: errors.New("down")},
		"unsure": {second: true},
		"slow":   {second: true, ok: true, wait: time.Minute},
	} {
		t.Run(name, func(t *testing.T) {
			service := NewService(ServiceConfig{TitleJudge: judge, TitleJudgeTimeout: 20 * time.Millisecond})
			started := time.Now()
			got := service.cleanTitles(t.Context(), []Candidate{upload("Clash - MrSocks", "somebody")})
			if got[0].Title != "Clash - MrSocks" || got[0].Artist != "" {
				t.Errorf("got %+v", got[0])
			}
			if time.Since(started) > 2*time.Second {
				t.Error("search waited past the model timeout")
			}
		})
	}
}

func TestCleanTitlesCachesAnswersAndLimitsQuestions(t *testing.T) {
	judge := &fakeTitleJudge{second: true, ok: true}
	service := NewService(ServiceConfig{TitleJudge: judge, TitleCache: &fakeTitleCache{values: map[string]string{}}})
	for range 2 {
		if got := service.cleanTitles(t.Context(), []Candidate{upload("Clash - MrSocks", "somebody")}); got[0].Artist != "MrSocks" {
			t.Fatalf("got %+v", got[0])
		}
	}
	if len(judge.asked) != 1 {
		t.Fatalf("asked %d times, want 1", len(judge.asked))
	}
	var many []Candidate
	for i := range 40 {
		name := string(rune('a'+i/26)) + string(rune('a'+i%26))
		many = append(many, upload("left"+name+" - right"+name, "somebody"))
	}
	service.cleanTitles(t.Context(), many)
	if len(judge.asked) != 1+maxTitleQuestions {
		t.Fatalf("asked %d times, want %d", len(judge.asked), 1+maxTitleQuestions)
	}
}

func TestDecisionTitleJudge(t *testing.T) {
	status, reply, calls := http.StatusOK, `{"answers":{"artist":{"choice":"second","probabilities":{"first":0.1,"second":0.9}}}}`, 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		var body struct {
			Model     string
			State     string
			Questions map[string]decisionQuestion
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil || r.URL.Path != "/v1/systemone" || r.Header.Get("Authorization") != "Bearer fixture" ||
			body.Model != "m" || body.Questions["artist"].Criteria["second"] != "MrSocks" {
			t.Errorf("unexpected request %s %+v %v", r.URL.Path, body, err)
		}
		w.WriteHeader(status)
		_, _ = w.Write([]byte(reply))
	}))
	defer server.Close()
	question := TitleQuestion{Title: "Clash - MrSocks", Uploader: "somebody", First: "Clash", Second: "MrSocks"}
	judge := NewDecisionTitleJudge(DecisionTitleJudgeConfig{Enabled: true, BaseURL: server.URL + "/v1/", Model: "m", APIKey: "fixture"})

	if second, ok, err := judge.ArtistSecond(t.Context(), question); !second || !ok || err != nil {
		t.Fatalf("got %v %v %v", second, ok, err)
	}
	reply = `{"answers":{"artist":{"choice":"second","probabilities":{"first":0.45,"second":0.55}}}}`
	if _, ok, err := judge.ArtistSecond(t.Context(), question); ok || err != nil {
		t.Fatalf("a weak answer must not count: %v %v", ok, err)
	}
	reply = `{"answers":{}}`
	if _, ok, err := judge.ArtistSecond(t.Context(), question); ok || err == nil {
		t.Fatalf("a missing answer must be an error: %v %v", ok, err)
	}
	status = http.StatusTooManyRequests
	_, _, _ = judge.ArtistSecond(t.Context(), question)
	before := calls
	if _, _, err := judge.ArtistSecond(t.Context(), question); !errors.Is(err, errTitleJudgeResting) || calls != before {
		t.Fatalf("a refused key must pause requests: %v", err)
	}

	for _, cfg := range []DecisionTitleJudgeConfig{
		{BaseURL: "https://x", Model: "m", APIKey: "fixture"},
		{Enabled: true, BaseURL: "https://x", Model: "m"},
	} {
		if NewDecisionTitleJudge(cfg) != nil {
			t.Errorf("judge must be off for %+v", cfg)
		}
	}
}

func TestTidyTitle(t *testing.T) {
	for _, tc := range [][3]string{
		{"SAY3AM - Liar | Outsider House | NCS - Copyright Free Music", "NoCopyrightSounds", "SAY3AM - Liar | Outsider House"},
		{"Pirapus - Avenues [Drum & Bass | Monstercat]", "Monstercat Uncaged", "Pirapus - Avenues"},
		{"Phonk Killer - Trunk (Slowed + Reverb) [HQ]", "VANTAGE MUSIC", "Phonk Killer - Trunk (Slowed + Reverb)"},
		{"Rosalía - Malamente | Later... with Jools Holland", "BBC Music", "Rosalía - Malamente | Later... with Jools Holland"},
		{"ROSALÍA Sings Shakira and \"Malamente\" | ELLE", "ELLE", "ROSALÍA Sings Shakira and \"Malamente\""},
		{"Four Tet - Baby (Official Music Video)", "Four Tet", "Four Tet - Baby (Official Music Video)"},
		{"Boxplot - Song (Official Audio)", "UKF", "Boxplot - Song"},
		{"Artist - Song [Live | Artist]", "Artist", "Artist - Song [Live | Artist]"},
		{"[HD]", "someone", "[HD]"},
	} {
		if got := tidyTitle(tc[0], tc[1]); got != tc[2] {
			t.Errorf("tidyTitle(%q, %q) = %q, want %q", tc[0], tc[1], got, tc[2])
		}
	}
}

func TestRankByQuery(t *testing.T) {
	rank := func(query string, titles ...string) []string {
		var items []Candidate
		for _, title := range titles {
			items = append(items, Candidate{Title: title})
		}
		var out []string
		for _, item := range rankByQuery(query, items) {
			out = append(out, item.Title)
		}
		return out
	}
	for _, tc := range []struct {
		query    string
		in, want []string
	}{
		{"tanuki radiant memories", []string{"Radiant Perfume Review", "TANUKI Radiant Memories (Slowed)", "TANUKI Radiant Memories"}, []string{"TANUKI Radiant Memories", "TANUKI Radiant Memories (Slowed)", "Radiant Perfume Review"}},
		{"radiant memories slowed", []string{"Radiant Memories", "Radiant Memories (Slowed)"}, []string{"Radiant Memories (Slowed)", "Radiant Memories"}},
		{"rosalia malamente", []string{"Bizcochito", "ROSALÍA MALAMENTE"}, []string{"ROSALÍA MALAMENTE", "Bizcochito"}},
		{"rosalía malamente", []string{"Bizcochito", "ROSALIA MALAMENTE"}, []string{"ROSALIA MALAMENTE", "Bizcochito"}},
		{"yoru ni kakeru", []string{"夜に駆ける", "Yoru ni Kakeru piano"}, []string{"夜に駆ける", "Yoru ni Kakeru piano"}},
		{"夜に駆ける", []string{"群青", "YOASOBI「夜に駆ける」"}, []string{"YOASOBI「夜に駆ける」", "群青"}},
		{"tanuki radiant memories", []string{"Radiant Memories", "群青"}, []string{"Radiant Memories", "群青"}},
		{"oliver anthony rich men", []string{"Oliver Anthony Rich Men (Live)", "Oliver Anthony Rich Men"}, []string{"Oliver Anthony Rich Men", "Oliver Anthony Rich Men (Live)"}},
		{"pink floyd comfortably numb", []string{"Pink Floyd", "Pink Floyd Comfortably"}, []string{"Pink Floyd Comfortably", "Pink Floyd"}},
		{"aimyon kimi wa rock wo kikanai", []string{"Aimyon rock reaction", "君はロックを聴かない"}, []string{"君はロックを聴かない", "Aimyon rock reaction"}},
		{"gurenge lisa", []string{"Lisa reaction", "紅蓮華"}, []string{"紅蓮華", "Lisa reaction"}},
		{"yoru ni kakeru", []string{"Я не хочу", "Yoru ni Kakeru"}, []string{"Yoru ni Kakeru", "Я не хочу"}},
		{"live forever", []string{"Live Forever", "Forever"}, []string{"Live Forever", "Forever"}},
	} {
		if got := rank(tc.query, tc.in...); !slices.Equal(got, tc.want) {
			t.Errorf("%q: got %q, want %q", tc.query, got, tc.want)
		}
	}
}
