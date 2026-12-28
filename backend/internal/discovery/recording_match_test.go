package discovery

import (
	"context"
	"slices"
	"strings"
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

func TestFindRecordingSourcesRanksExactPublicTracks(t *testing.T) {
	facts := RecordingFacts{Title: "Signal", Artists: []string{"Singer", "Guest"}, LengthMs: 180000}
	row := func(link, title, artist string) Candidate {
		return Candidate{Provider: "youtube", SourceURL: link, Title: title, Artist: artist, DurationMs: 180000, Downloadable: true}
	}
	const a = "https://www.youtube.com/watch?v=aaaaaaaaaaa"
	const b = "https://www.youtube.com/watch?v=bbbbbbbbbbb"
	const c = "https://soundcloud.com/singer/signal"
	const d = "https://www.youtube.com/watch?v=ddddddddddd"
	const musicB = "https://music.youtube.com/watch?v=bbbbbbbbbbb"
	sound := row(c+"?utm_source=fixture", "Signal", "Singer")
	sound.Provider = "soundcloud"
	sound.Uploader = "Singer Official"
	wrongLength := row("https://www.youtube.com/watch?v=eeeeeeeeeee", "Signal", "Singer")
	wrongLength.DurationMs = 183001
	alternate := row("https://www.youtube.com/watch?v=fffffffffff", "Signal", "Singer")
	alternate.Metadata = map[string]any{"duplicateSurfaceTitle": "Signal (Karaoke)"}
	version := row("https://www.youtube.com/watch?v=ggggggggggg", "Signal", "Singer")
	version.Metadata = map[string]any{"track": "Signal (Instrumental)"}
	cover := row("https://www.youtube.com/watch?v=hhhhhhhhhhh", "Signal", "Cover band")
	cover.Uploader = "Singer"
	conflictingID := row(a, "Signal", "Singer")
	conflictingID.SourceID = "bbbbbbbbbbb"
	service := NewService(ServiceConfig{DefaultProviders: []string{"youtube", "soundcloud"}, Providers: []Provider{
		recordingSearchProvider{"youtube", func(ctx context.Context, query string, limit int) ([]Candidate, error) {
			if _, ok := ctx.Deadline(); !ok || query != "Singer Signal" || limit != 4 {
				t.Errorf("deadline=%v query=%q limit=%d", ok, query, limit)
			}
			return []Candidate{
				row(a, "Singer - Signal", ""), row(musicB+"&si=fixture", "Signal", "Singer"),
				row(b, "Signal ft. Guest", "Singer"), row("https://youtu.be/ddddddddddd", "Signal (Official Audio)", "Singer"),
			}, nil
		}},
		fakeProvider{name: "soundcloud", items: []Candidate{sound, sound}},
	}})
	got, partial := service.FindRecordingSources(t.Context(), facts)
	if partial || !slices.EqualFunc(got, []string{b, d, c, a}, func(match RecordingMatch, key string) bool { return match.URL == key && match.DurationMs == 180000 }) || got[2].Uploader != "Singer Official" || got[2].Title != "Signal" {
		t.Fatalf("ranked links=%v partial=%v", got, partial)
	}
	for _, bad := range []Candidate{
		row(a, "Signal (Live)", "Singer"), row(a, "Signal (Remix)", "Singer"), wrongLength, alternate, version, cover, conflictingID,
		row(a+"&list=playlist", "Signal", "Singer"), row(c, "Signal", "Singer"), row("https://invalid.test/song", "Signal", "Singer"),
	} {
		svc := NewService(ServiceConfig{Providers: []Provider{fakeProvider{name: "youtube", items: []Candidate{bad}}}})
		if links, partial := svc.FindRecordingSources(t.Context(), facts); len(links) != 0 || partial {
			t.Errorf("unexpected match for %+v: links=%v partial=%v", bad, links, partial)
		}
	}
}

func TestRecordingLabelIsBoundedDisplayText(t *testing.T) {
	for _, bad := range []string{"https://example.invalid/note", "line\nfeed", "cookie: hidden", "abc\x00def"} {
		if recordingLabel(bad) != "" {
			t.Fatal("unsafe upload label")
		}
	}
	if got := recordingLabel(strings.Repeat("声", 257)); got != strings.Repeat("声", 256) {
		t.Fatal("UTF-8 label was split")
	}
}

func TestFindRecordingSourcesDoesNotSearchVersionedOrUnusableFacts(t *testing.T) {
	service := NewService(ServiceConfig{Providers: []Provider{recordingSearchProvider{"youtube", func(context.Context, string, int) ([]Candidate, error) {
		t.Error("unexpected provider search")
		return nil, nil
	}}}})
	for _, facts := range []RecordingFacts{
		{Title: "Signal", Artists: []string{"Singer"}, LengthMs: 180000, Version: "live, 2020"},
		{Title: "Signal", Artists: []string{"Singer"}, LengthMs: 180000, Version: "explicit"},
		{Title: "Signal (Radio Edit)", Artists: []string{"Singer"}, LengthMs: 180000},
		{Title: "Signal - Live", Artists: []string{"Singer"}, LengthMs: 180000},
		{Title: "Signal", Artists: []string{"Singer"}},
		{Title: "Signal", LengthMs: 180000},
		{Title: "(Official Audio)", Artists: []string{"Singer"}, LengthMs: 180000},
		{Title: "Signal\n", Artists: []string{"Singer"}, LengthMs: 180000},
		{Title: strings.Repeat("x", 2049), Artists: []string{"Singer"}, LengthMs: 180000},
	} {
		if links, partial := service.FindRecordingSources(t.Context(), facts); len(links) != 0 || partial {
			t.Fatalf("ineligible facts yielded links=%v partial=%v", links, partial)
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if links, partial := service.FindRecordingSources(ctx, RecordingFacts{Title: "Signal", Artists: []string{"Singer"}, LengthMs: 180000}); len(links) != 0 || !partial {
		t.Fatalf("canceled: links=%v partial=%v", links, partial)
	}
}

func TestFindRecordingSourcesReportsPartialWithoutLosingEarlierMatches(t *testing.T) {
	const watch = "https://www.youtube.com/watch?v=aaaaaaaaaaa"
	facts := RecordingFacts{Title: "Live Forever", Artists: []string{"Singer"}, LengthMs: 180000}
	good := Candidate{Provider: "youtube", SourceURL: watch, Title: facts.Title, Artist: "Singer", DurationMs: facts.LengthMs, Downloadable: true}
	yt := fakeProvider{name: "youtube", items: []Candidate{good}}
	for _, tc := range []struct {
		name      string
		providers []Provider
	}{
		{"provider timeout", []Provider{yt, fakeProvider{name: "soundcloud", delay: time.Minute}}},
		{"one YouTube search failed", []Provider{newCombinedProvider("youtube", []Provider{yt, fakeProvider{name: "youtube", err: context.DeadlineExceeded}})}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				service := NewService(ServiceConfig{Providers: tc.providers})
				ctx, cancel := context.WithTimeout(t.Context(), time.Second)
				defer cancel()
				start := time.Now()
				got, partial := service.FindRecordingSources(ctx, facts)
				if !slices.Equal(got, []RecordingMatch{{URL: watch, Title: facts.Title, DurationMs: facts.LengthMs}}) || !partial || time.Since(start) > time.Second {
					t.Fatalf("links=%v partial=%v after %s", got, partial, time.Since(start))
				}
			})
		})
	}
	conflict := good
	conflict.SourceURL = "https://music.youtube.com/watch?v=aaaaaaaaaaa"
	conflict.Title = "Live Forever (Live)"
	for _, rows := range [][]Candidate{{good, conflict}, {conflict, good}} {
		service := NewService(ServiceConfig{Providers: []Provider{fakeProvider{name: "youtube", items: rows}}})
		if got, partial := service.FindRecordingSources(t.Context(), facts); len(got) != 0 || partial {
			t.Errorf("conflicting titles for the same video: links=%v partial=%v", got, partial)
		}
	}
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
