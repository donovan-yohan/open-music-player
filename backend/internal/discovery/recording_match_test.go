package discovery

import (
	"context"
	"testing"
	"testing/synctest"
	"time"
)

func TestSelectRecordingMatch(t *testing.T) {
	facts := RecordingFacts{Title: "Moony Eyes (feat. Such)", Artists: []string{"rejection", "Such"}, LengthMs: 246000}
	row := func(id, title, artist, uploader string, ms int) Candidate {
		return Candidate{Provider: "youtube", SourceURL: "https://www.youtube.com/watch?v=" + id, Title: title, Artist: artist, Uploader: uploader, DurationMs: ms, Downloadable: true}
	}
	const a, b = "aaaaaaaaaaa", "bbbbbbbbbbb"
	url := func(id string) string { return "https://www.youtube.com/watch?v=" + id }
	for _, tc := range []struct {
		name string
		rows []Candidate
		want string
	}{
		{"artist upload with joined credits", []Candidate{row(a, "Moony eyes (feat. Such)", "rejection, Such", "", 246500)}, url(a)},
		{"topic channel", []Candidate{row(a, "Moony eyes", "", "rejection - Topic", 246000)}, url(a)},
		{"official upload suffix", []Candidate{row(a, "rejection - Moony Eyes ft. Such [Official Video]", "", "rejection", 246000)}, url(a)},
		{"reupload loses to the artist", []Candidate{row(a, "rejection - Moony Eyes", "", "Some Channel", 246000), row(b, "Moony Eyes", "rejection", "", 247000)}, url(b)},
		{"reupload with matching length", []Candidate{row(a, "rejection - Moony Eyes", "", "Some Channel", 246000)}, url(a)},
		{"reupload without a length", []Candidate{row(a, "rejection - Moony Eyes", "", "Some Channel", 0)}, ""},
		{"remix", []Candidate{row(a, "rejection feat.Such - Moony Eyes (Dyako Remix)", "", "Dyako", 246000)}, ""},
		{"sped up", []Candidate{row(a, "Moony Eyes (Sped Up)", "rejection", "", 246000)}, ""},
		{"live", []Candidate{row(a, "Moony Eyes - Live", "rejection", "", 246000)}, ""},
		{"same title by another artist", []Candidate{row(a, "Moony eyes", "Ionela Luntrasu", "", 246000)}, ""},
		{"artist name inside a longer name", []Candidate{row(a, "Moony eyes", "rejections club", "", 246000)}, ""},
		{"different length", []Candidate{row(a, "Moony Eyes", "rejection", "", 163000)}, ""},
		{"length at the tolerance", []Candidate{row(a, "Moony Eyes", "rejection", "", 249000)}, url(a)},
		{"length past the tolerance", []Candidate{row(a, "Moony Eyes", "rejection", "", 249001)}, ""},
		{"artist upload without a length", []Candidate{row(a, "Moony Eyes", "rejection", "", 0)}, ""},
		{"instrumental after a bare credit", []Candidate{row(a, "rejection - Moony Eyes ft. Such (Instrumental)", "rejection", "", 246000)}, ""},
		{"karaoke after a bare credit", []Candidate{row(a, "rejection - Moony Eyes ft. Such (Karaoke Version)", "", "Sing King", 246000)}, ""},
		{"remix after a bare credit", []Candidate{row(a, "Moony Eyes feat. Such (Dyako Remix)", "rejection", "", 245000)}, ""},
		{"instrumental inside the credit", []Candidate{row(a, "Moony Eyes (feat. Such - Instrumental)", "rejection", "", 246000)}, ""},
		{"live after a bare credit", []Candidate{row(a, "Moony Eyes ft. Such - Live", "rejection", "", 246000)}, ""},
		{"cover that names the original", []Candidate{row(a, "rejection - Moony Eyes", "Vitamin String Quartet", "", 246000)}, ""},
		{"not downloadable", []Candidate{{Provider: "youtube", SourceURL: url(a), Title: "Moony Eyes", Artist: "rejection", DurationMs: 246000}}, ""},
		{"no results", nil, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := selectRecordingMatch(facts, tc.rows); got != tc.want {
				t.Fatalf("got %q, want %q", got, tc.want)
			}
		})
	}
	remix := RecordingFacts{Title: "Moony Eyes (Dyako Remix)", Artists: []string{"rejection", "Such"}, LengthMs: 235000}
	if got := selectRecordingMatch(remix, []Candidate{row(a, "rejection feat.Such - Moony Eyes (Dyako Remix)", "", "Ryuu Music", 236000)}); got != url(a) {
		t.Fatalf("requested remix: %q", got)
	}
	for _, tc := range []struct{ wanted, offered string }{
		{"Moony Eyes feat. Such (Dyako Remix)", "Moony Eyes feat. Such"},
		{"Moony Eyes feat. Such Live", "Moony Eyes"},
		{"Moony Eyes (feat. Such Instrumental)", "Moony Eyes (feat. Such)"},
		{"Prelude in C minor", "Prelude in C♯ minor"},
		{"Song ❶", "Song ❷"},
		{"二", "二〇"},
		{"❤️", "☀️"},
	} {
		facts := RecordingFacts{Title: tc.wanted, Artists: []string{"rejection", "Such"}, LengthMs: 246000}
		if got := selectRecordingMatch(facts, []Candidate{row(a, tc.offered, "rejection", "", 246000)}); got != "" {
			t.Fatalf("%q matched %q", tc.wanted, tc.offered)
		}
		if got := selectRecordingMatch(facts, []Candidate{row(a, tc.wanted, "rejection", "", 246000)}); got != url(a) {
			t.Fatalf("%q did not match itself", tc.wanted)
		}
	}
	for _, title := range []string{
		"Moony Eyes ft. Such Instrumental",
		"Moony Eyes ft. Such Live at Budokan",
		"Moony Eyes (feat. Such Instrumental)",
		"Moony Eyes (feat. Such, Dyako Remix)",
		"Moony Eyes ft. Such （Instrumental）",
		"Moony Eyes ft. Such 【Instrumental】",
		"Moony Eyes ft. Such / Live",
		"Moony Eyes ft. Such: Live",
		"Moony Eyes ft. Such ~ Instrumental",
		"Moony Eyes ft. Such [Official Audio] Instrumental",
		"Moony Eyes ft. Someone Else",
		"rejection ft. Such Instrumental - Moony Eyes",
		"rejection - Moony Eyes ft. Such Karaoke Version",
	} {
		for _, wanted := range []string{"Moony Eyes", facts.Title} {
			facts := RecordingFacts{Title: wanted, Artists: facts.Artists, LengthMs: facts.LengthMs}
			for _, candidate := range []Candidate{row(a, title, "rejection", "", 246000), row(a, title, "", "Sing King", 246000)} {
				if got := selectRecordingMatch(facts, []Candidate{candidate}); got != "" {
					t.Errorf("%q matched %q", wanted, title)
				}
			}
		}
	}
	guests := RecordingFacts{Title: "Song", Artists: []string{"Lead", "JAY-Z", "Tyler, The Creator"}, LengthMs: 200000}
	for _, title := range []string{"Song (feat. Jay-Z & Tyler, The Creator)", "Lead - Song ft. Jay-Z, Tyler, The Creator", "Lead ft. Jay-Z - Song", "Song ft. JAY-Z (Official Audio)", "Song （feat． JAY-Z）", "Song ft. Tyler The Creator"} {
		if got := selectRecordingMatch(guests, []Candidate{row(a, title, "Lead", "", 200000)}); got != url(a) {
			t.Errorf("credited guests: %q did not match", title)
		}
	}
	unnamed := RecordingFacts{Title: "(Audio)", Artists: []string{"rejection"}, LengthMs: 246000}
	for _, title := range []string{"???", "rejection - (Official Video)"} {
		if got := selectRecordingMatch(unnamed, []Candidate{row(a, title, "rejection", "", 246000)}); got != "" {
			t.Errorf("a title that is only an upload label matched %q", title)
		}
	}
	merged := row(a, "Moony Eyes", "rejection", "", 246000)
	merged.Metadata = map[string]interface{}{"duplicateSurfaceTitle": "rejection - Moony Eyes (Live)"}
	if got := selectRecordingMatch(facts, []Candidate{merged}); got != "" {
		t.Fatal("a live title on another surface was ignored")
	}
	merged.Metadata["duplicateSurfaceTitle"] = "rejection - Moony Eyes (Official Video)"
	if got := selectRecordingMatch(facts, []Candidate{merged}); got != url(a) {
		t.Fatal("matching titles on both surfaces were refused")
	}
	if got := selectRecordingMatch(RecordingFacts{Title: "海", Artists: []string{"夜"}, LengthMs: 200000}, []Candidate{row(a, "海", "夜", "", 200000)}); got != url(a) {
		t.Fatalf("title without case: %q", got)
	}
}

type recordingSearchProvider struct {
	name   string
	search func(context.Context, string, int) ([]Candidate, error)
}

func (p recordingSearchProvider) Name() string { return p.name }
func (p recordingSearchProvider) Search(ctx context.Context, query string, limit int) ([]Candidate, error) {
	return p.search(ctx, query, limit)
}

func TestFindRecordingSourceKeepsAMatchWhenAnotherProviderStalls(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		searches := 0
		service := NewService(ServiceConfig{DefaultProviders: []string{"youtube", "soundcloud"}, Providers: []Provider{
			recordingSearchProvider{"youtube", func(_ context.Context, query string, limit int) ([]Candidate, error) {
				searches++
				if query != "rejection Moony Eyes" || limit != recordingMatchLimit {
					t.Errorf("query=%q limit=%d", query, limit)
				}
				return []Candidate{{Provider: "youtube", SourceURL: "https://www.youtube.com/watch?v=aaaaaaaaaaa", Title: "Moony Eyes", Artist: "rejection", DurationMs: 246000, Downloadable: true}}, nil
			}},
			recordingSearchProvider{"soundcloud", func(ctx context.Context, _ string, _ int) ([]Candidate, error) {
				<-ctx.Done()
				return nil, ctx.Err()
			}},
		}})
		ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
		defer cancel()
		started := time.Now()
		facts := RecordingFacts{Title: "Moony Eyes", Artists: []string{"rejection"}, LengthMs: 246000}
		if got := service.FindRecordingSource(ctx, facts); got != "https://www.youtube.com/watch?v=aaaaaaaaaaa" || time.Since(started) > 3*time.Second {
			t.Fatalf("got %q after %s", got, time.Since(started))
		}
		facts.LengthMs = 0
		if got := service.FindRecordingSource(ctx, facts); got != "" || searches != 1 {
			t.Fatalf("unmeasured recording: %q after %d searches", got, searches)
		}
	})
}
