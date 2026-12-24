package discovery

import "testing"

func TestSelectRecordingMatch(t *testing.T) {
	facts := RecordingFacts{Title: "Moony Eyes (feat. Such)", Artists: []string{"rejection"}, LengthMs: 246000}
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
		{"no results", nil, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := selectRecordingMatch(facts, tc.rows); got != tc.want {
				t.Fatalf("got %q, want %q", got, tc.want)
			}
		})
	}
	remix := RecordingFacts{Title: "Moony Eyes (Dyako Remix)", Artists: []string{"rejection"}, LengthMs: 235000}
	if got := selectRecordingMatch(remix, []Candidate{row(a, "rejection feat.Such - Moony Eyes (Dyako Remix)", "", "Ryuu Music", 236000)}); got != url(a) {
		t.Fatalf("requested remix: %q", got)
	}
	unmeasured := RecordingFacts{Title: "海", Artists: []string{"夜"}}
	if got := selectRecordingMatch(unmeasured, []Candidate{row(a, "夜 - 海", "", "Reuploads", 1000), row(b, "海", "夜", "", 200000)}); got != url(b) {
		t.Fatalf("recording without a length: %q", got)
	}
}
