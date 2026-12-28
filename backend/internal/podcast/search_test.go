package podcast

import (
	"fmt"
	"strings"
	"testing"
	"time"
)

func archiveItem(title, published, extra string) string {
	return fmt.Sprintf(`<item><title>%[1]s</title><guid>%[1]s</guid><pubDate>%[2]s</pubDate>%[3]s%[4]s</item>`, title, published, extra, rssAudio)
}

func searchArchive(t *testing.T) *Show {
	t.Helper()
	return testFeed(t, Source{ID: "cloud", Aliases: []string{"CSB", "Radio Cloud"}},
		archiveItem("CSB403: Café", "2026-07-01T02:30:00Z", `<description>First</description><content:encoded><![CDATA[<p>Flying <i>lemurs</i></p><script>invisible</script>]]></content:encoded>`)+
			archiveItem("Flying Ship", "2024-06-01", `<itunes:episode>401</itunes:episode>`)+
			archiveItem("Short", "2026-07-10", `<itunes:summary>Flying lessons</itunes:summary>`)+
			archiveItem("CSB 1403", "2025-06-10", `<itunes:subtitle>Café</itunes:subtitle>`)+
			archiveItem("December", "2025-12-31", ``)+
			archiveItem("June Carter", "unknown", ``))
}

func assertTitles(t *testing.T, p Page, want string) {
	t.Helper()
	if p.Results == nil {
		t.Fatal("missing results array")
	}
	var titles []string
	for _, e := range p.Results {
		titles = append(titles, e.Title)
	}
	if got := strings.Join(titles, ","); got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
}

func TestSearchRanking(t *testing.T) {
	show := searchArchive(t)
	for query, want := range map[string]string{
		"   ":                       "Short,CSB403: Café,December,CSB 1403,Flying Ship,June Carter",
		"CSB403":                    "CSB403: Café",
		"csb   403":                 "CSB403: Café",
		"403":                       "CSB403: Café",
		"CSB 401":                   "Flying Ship",
		"cloud SOUND broadcast 401": "Flying Ship",
		"radio cloud 1403":          "CSB 1403",
		"csb flying":                "Flying Ship,Short,CSB403: Café",
		"flying lemurs":             "CSB403: Café",
		"invisible":                 "",
		"cafe":                      "CSB403: Café,CSB 1403",
		"June Carter":               "June Carter",
		"csb June Carter":           "June Carter",
		"none":                      "",
	} {
		t.Run(query, func(t *testing.T) {
			p := Search([]*Show{show}, query, time.Time{}, 0, 20)
			assertTitles(t, p, want)
			if p.Period != "" || p.HasMore || p.Enabled || p.Partial {
				t.Errorf("unexpected page flags for %q", query)
			}
		})
	}
}

func TestSearchWholeUnicodeEpisodeNumber(t *testing.T) {
	show := testFeed(t, Source{ID: "cloud"},
		archiveItem("CSB٤٠٣", "2026-06-01", "")+archiveItem("CSB٤٠٣٠", "2026-06-02", ""))
	assertTitles(t, Search([]*Show{show}, "٤٠٣", time.Time{}, 0, 5), "CSB٤٠٣")
}

func TestSearchRejectedNoise(t *testing.T) {
	show := searchArchive(t)
	assertTitles(t, Search([]*Show{show}, "?!", time.Now(), 0, 5), "")
}

func TestSearchPages(t *testing.T) {
	show := searchArchive(t)
	another := testFeed(t, Source{ID: "two", Aliases: []string{"Other"}},
		archiveItem("Tie", "2026-07-10", `<description>CSB</description>`))
	shows := []*Show{show, another}
	page := Search(shows, "", time.Time{}, 0, 1)
	next := Search([]*Show{another, show}, "", time.Time{}, 1, 1)
	all := Search(shows, "", time.Time{}, 0, 7)
	if !page.HasMore || !next.HasMore || all.HasMore || len(all.Results) != 7 || len(page.Results) != 1 ||
		len(next.Results) != 1 || page.Results[0].ID != all.Results[0].ID || next.Results[0].ID != all.Results[1].ID ||
		page.Results[0].ID == next.Results[0].ID {
		t.Fatal("unstable tied pagination")
	}
	assertTitles(t, Search(shows, "csb", time.Time{}, 5, 1), "June Carter")
	assertTitles(t, Search(shows, "other", time.Time{}, 0, 10), "Tie")
	assertTitles(t, Search(shows, "", time.Time{}, 7, 2), "")
	assertTitles(t, Search(nil, "", time.Time{}, 0, 10), "")
	if show.Episodes[0].Title != "CSB403: Café" {
		t.Fatal("changed snapshot order")
	}
}

func TestSearchCalendar(t *testing.T) {
	show := searchArchive(t)
	for _, tc := range []struct{ today, q, period, want string }{
		{"2026-07-31", "CSB june", "June 2026", "CSB403: Café"},
		{"2026-12-28", "june", "June 2026", "CSB403: Café"},
		{"2026-12-28", "CSB june 2031", "June 2031", ""},
		{"2026-06-01", "csb JUN.", "June 2026", "CSB403: Café"},
		{"2026-04-01", "cloud sound broadcast june 2026", "June 2026", "CSB403: Café"},
		{"2026-04-01", "csb June", "June 2025", "CSB 1403"},
		{"2026-07-31", "CSB 2024", "2024", "Flying Ship"},
		{"2026-07-31", "CSB last month", "June 2026", "CSB403: Café"},
		{"2026-01-31", "last month", "December 2025", "December"},
		{"2027-07-31", "CSB june", "June 2027", ""},
		{"2027-07-31", "CSB Sept", "September 2026", ""},
		{"2026-07-31", "2026", "2026", "Short,CSB403: Café"},
		{"2026-07-31", "csb june carter", "", "June Carter"},
	} {
		t.Run(tc.today+tc.q, func(t *testing.T) {
			now, err := time.Parse(time.DateOnly, tc.today)
			if err != nil {
				t.Fatal(err)
			}
			p := Search([]*Show{show}, tc.q, now, 0, 100)
			if p.Period != tc.period {
				t.Errorf("got period %q want %q", p.Period, tc.period)
			}
			assertTitles(t, p, tc.want)
		})
	}
}
