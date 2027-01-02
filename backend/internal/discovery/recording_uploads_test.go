package discovery

import (
	"context"
	"errors"
	"testing"
)

func TestCompareUploads(t *testing.T) {
	popOff := RecordingFacts{Title: "Pop Off Pop Off", Artists: []string{"KiiiKiii"}, LengthMs: 141285}
	remix := RecordingFacts{Title: "Pop Off Pop Off (Club Remix)", Artists: []string{"KiiiKiii"}, LengthMs: 141285}
	live := RecordingFacts{Title: "Pop Off Pop Off", Artists: []string{"KiiiKiii"}, LengthMs: 141285, Version: "live"}
	for _, tt := range []struct {
		name            string
		song            RecordingFacts
		title, uploader string
		ms              int
		fit             UploadFit
		word            string
		differs         bool
	}{
		{"own upload", popOff, "Pop Off Pop Off", "KiiiKiii - Topic", 141000, FitLikely, "", false},
		{"upload label is not a version", popOff, "KiiiKiii - Pop Off Pop Off (Official Audio)", "someone", 142000, FitLikely, "", false},
		{"only the upload names a version", popOff, "KiiiKiii - Pop Off Pop Off (sped up)", "someone", 139000, FitPossible, "sped up", true},
		{"only the song names a version", remix, "KiiiKiii - Pop Off Pop Off", "KiiiKiii", 141000, FitPossible, "", true},
		{"only the song's note names one", live, "KiiiKiii - Pop Off Pop Off", "KiiiKiii", 141000, FitPossible, "", true},
		{"both name the same version", live, "Pop Off Pop Off (Live)", "KiiiKiii", 141000, FitPossible, "", false},
		{"original mix is the song", popOff, "Pop Off Pop Off (Original Mix)", "KiiiKiii", 141000, FitPossible, "", false},
		{"a version in Korean", popOff, "KiiiKiii 'Pop Off Pop Off' 안무 영상", "KiiiKiii", 147000, FitPossible, "안무", true},
		{"longer by less than ten seconds or percent", popOff, "Pop Off Pop Off MV", "KiiiKiii", 141285 + 14128, FitPossible, "", false},
		{"longer by more", popOff, "Pop Off Pop Off MV", "KiiiKiii", 141285 + 14129, FitOther, "", true},
		{"unknown length", popOff, "Pop Off Pop Off", "KiiiKiii", 0, FitPossible, "", false},
		{"same artist, another song", popOff, "KiiiKiii - SWEET SOUR", "KiiiKiii", 141000, FitPossible, "", false},
		{"part of a word is not the title", RecordingFacts{Title: "Go", Artists: []string{"Ann"}, LengthMs: 141000}, "Google Annual Report", "Annex", 141000, FitOther, "", false},
		{"a title inside Korean text", RecordingFacts{Title: "밤편지", Artists: []string{"아이유"}, LengthMs: 253000}, "[아이유]밤편지MV가사", "가사채널", 254000, FitPossible, "", false},
	} {
		t.Run(tt.name, func(t *testing.T) {
			got := compareUploads(tt.song, "", []Candidate{{
				Provider: "youtube", SourceURL: "https://www.youtube.com/watch?v=ABCDEFGHIJK", SourceID: "ABCDEFGHIJK",
				Title: tt.title, Uploader: tt.uploader, DurationMs: tt.ms, Downloadable: true,
			}})
			if len(got) != 1 || got[0].Fit != tt.fit || got[0].VersionWord != tt.word || got[0].Differs != tt.differs {
				t.Fatalf("got %+v", got)
			}
			if known := tt.ms > 0; known != (got[0].LengthDeltaMs != nil) || known && *got[0].LengthDeltaMs != tt.ms-tt.song.LengthMs {
				t.Fatalf("length delta = %v", got[0].LengthDeltaMs)
			}
			if likely := matcherAccepts(t, tt.song, tt.title, tt.uploader, tt.ms); likely != (got[0].Fit == FitLikely) {
				t.Fatalf("fit %s, but automatic matching accepts it: %v", got[0].Fit, likely)
			}
		})
	}
}

type oneUpload struct {
	name   string
	result []Candidate
}

func (p oneUpload) Name() string { return p.name }
func (p oneUpload) Search(context.Context, string, int) ([]Candidate, error) {
	if p.result == nil {
		return nil, errors.New("down")
	}
	return p.result, nil
}

// matcherAccepts asks the matcher behind /sources about one upload.
func matcherAccepts(t *testing.T, song RecordingFacts, title, uploader string, ms int) bool {
	t.Helper()
	service := NewService(ServiceConfig{Providers: []Provider{oneUpload{"youtube", []Candidate{{
		Provider: "youtube", SourceURL: "https://www.youtube.com/watch?v=ABCDEFGHIJK", SourceID: "ABCDEFGHIJK", Title: title, Uploader: uploader, DurationMs: ms, Downloadable: true,
	}}}}, DefaultProviders: []string{"youtube"}})
	matches, _ := service.FindRecordingSources(t.Context(), song)
	return len(matches) > 0
}

func TestUploadOrderAndAutomaticPick(t *testing.T) {
	song := RecordingFacts{Title: "Pop Off Pop Off", Artists: []string{"KiiiKiii"}, LengthMs: 141285}
	row := func(provider, url, title, uploader string, ms int) Candidate {
		return Candidate{Provider: provider, SourceURL: url, Title: title, Uploader: uploader, DurationMs: ms, Downloadable: true}
	}
	const noise, own, other, linked = "https://www.youtube.com/watch?v=NoiseNoise1", "https://www.youtube.com/watch?v=OwnUpload11",
		"https://soundcloud.com/someone/pop-off-pop-off", "https://www.youtube.com/watch?v=LinkedByMB1"
	youtube := oneUpload{"youtube", []Candidate{
		row("youtube", noise, "Ten hours of rain", "Rain", 36000000),
		row("youtube", linked, "팝오프", "label", 200000),
		row("youtube", own, "Pop Off Pop Off", "KiiiKiii - Topic", 141000),
		row("youtube", "https://www.youtube.com/@KiiiKiii", "KiiiKiii", "KiiiKiii", 0), // a channel is not an upload
		row("youtube", "https://music.youtube.com/watch?v=OwnUpload11", "Pop Off Pop Off", "KiiiKiii", 141000),
	}}
	soundcloud := oneUpload{"soundcloud", []Candidate{row("soundcloud", other, "KiiiKiii - Pop Off Pop Off", "someone", 141000)}}
	service := NewService(ServiceConfig{Providers: []Provider{youtube, soundcloud}})
	order := func(found RecordingUploads) (urls []string, automatic string) {
		for _, upload := range found.Uploads {
			urls = append(urls, upload.URL)
			if upload.Automatic {
				automatic += upload.URL
			}
		}
		return urls, automatic
	}
	urls, automatic := order(service.SearchUploads(t.Context(), song, UploadQuery(song), "", ""))
	if len(urls) != 4 || urls[0] != own || urls[1] != other || urls[3] != noise && urls[2] != noise || automatic != own {
		t.Fatalf("uploads = %v, automatic = %q", urls, automatic)
	}
	if urls, automatic = order(service.SearchUploads(t.Context(), song, UploadQuery(song), "", linked)); urls[0] != linked || automatic != linked {
		t.Fatalf("with a MusicBrainz link: uploads = %v, automatic = %q", urls, automatic)
	}
	if _, automatic = order(service.SearchUploads(t.Context(), song, UploadQuery(song), "soundcloud", "")); automatic != "" {
		t.Fatalf("one provider cannot say what both would pick: %q", automatic)
	}

	down := NewService(ServiceConfig{Providers: []Provider{oneUpload{"youtube", nil}, soundcloud}})
	if found := down.SearchUploads(t.Context(), song, UploadQuery(song), "", ""); found.Failed() || len(found.Uploads) != 1 {
		t.Fatalf("one failed provider hid the other: %+v", found)
	}
	down = NewService(ServiceConfig{Providers: []Provider{oneUpload{"youtube", nil}, oneUpload{"soundcloud", nil}}})
	if found := down.SearchUploads(t.Context(), song, UploadQuery(song), "", ""); !found.Failed() || found.Uploads == nil {
		t.Fatalf("an outage looks like no result: %+v", found)
	}
}

// One video can carry two titles. If either names another take, it is no match.
func TestConflictingSurfacesAreNotLikely(t *testing.T) {
	song := RecordingFacts{Title: "Pop Off Pop Off", Artists: []string{"KiiiKiii"}, LengthMs: 141285}
	row := Candidate{Provider: "youtube", SourceURL: "https://www.youtube.com/watch?v=ABCDEFGHIJK", Title: "Pop Off Pop Off", Uploader: "KiiiKiii", DurationMs: 141000, Downloadable: true}
	other := row
	other.SourceURL, other.Title = "https://music.youtube.com/watch?v=ABCDEFGHIJK", "Pop Off Pop Off (Live)"
	for _, rows := range [][]Candidate{{row, other}, {other, row}} {
		if got := compareUploads(song, "", rows); len(got) != 1 || got[0].Fit != FitPossible {
			t.Fatalf("got %+v", got)
		}
	}
}
