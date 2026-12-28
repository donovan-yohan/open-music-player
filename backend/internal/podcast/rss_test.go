package podcast

import (
	"encoding/json"
	"fmt"
	"regexp"
	"strings"
	"testing"
	"time"
)

const rssHead = `<rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd" xmlns:content="http://purl.org/rss/1.0/modules/content/" xmlns:atom="http://www.w3.org/2005/Atom"><channel><title>Cloud Sound Broadcast</title>`
const rssTail = `</channel></rss>`
const rssAudio = `<enclosure url="http://cdn.example/show?sig=private" length="12345" type="audio/mpeg"/>`

func testFeed(t *testing.T, src Source, items string) *Show {
	t.Helper()
	show, err := ParseFeed(src, []byte(rssHead+items+rssTail), time.FixedZone("west", -4*3600))
	if err != nil {
		t.Fatal(err)
	}
	return show
}

func TestRSSMetadata(t *testing.T) {
	src := Source{ID: "cloud", URL: "https://pod.example/rss", Aliases: []string{"CSB"}}
	show := testFeed(t, src, `<itunes:title>Alternate</itunes:title>
 <item><title>CSB403: Bread &amp; Butter</title><itunes:title>Bread</itunes:title>
 <guid>internal-id</guid><pubDate>Wed, 1 Jul 2026 02:30:00 +0000</pubDate>
 <link>http://pod.example/403</link><atom:link href="https://other.example"/>
 <itunes:duration>1:02:03</itunes:duration><itunes:image href="http://art.example/item"/>
 <description><![CDATA[<p>Fish&nbsp;&amp; <a href="https://hidden.example">chips</a></p><style>hidden</style><script>bad()</script>]]></description>`+rssAudio+`</item>
 <item><itunes:title>Backup</itunes:title><itunes:duration>1:61</itunes:duration><pubDate>oops</pubDate>
 <link>https://pod.example/402?key=private</link><enclosure type="audio/ogg" length="-8" url="https://cdn.example/402"/></item>
 <image><url>http://art.example/show</url></image>`)
	src.Aliases[0] = "changed"
	if len(show.Episodes) != 2 || show.ID != "cloud" || show.Title != "Cloud Sound Broadcast" ||
		show.Aliases[0] != "CSB" {
		t.Fatalf("unexpected show: %+v", show)
	}
	e := show.Episodes[0]
	if e.Title != "CSB403: Bread & Butter" || e.Show != show.Title || e.ShowID != show.ID ||
		e.Date != "2026-06-30" || !e.PublishedAt.Equal(time.Date(2026, 7, 1, 2, 30, 0, 0, time.UTC)) ||
		e.DurationMS != 3723000 || e.SizeBytes != 12345 || !e.HasArtwork ||
		e.ArtworkURL != "https://art.example/item" || e.MediaType != "audio/mpeg" ||
		e.AudioURL != "https://cdn.example/show?sig=private" || e.Summary != "Fish & chips" ||
		e.PageURL != "https://pod.example/403" {
		t.Errorf("unexpected metadata: %+v", e)
	}
	e = show.Episodes[1]
	if e.Title != "Backup" || e.Date != "" || !e.PublishedAt.IsZero() || e.DurationMS != 0 || e.SizeBytes != 0 ||
		e.PageURL != "" || !e.HasArtwork || e.ArtworkURL != "https://art.example/show" {
		t.Errorf("unexpected fallback: %+v", e)
	}
	raw, err := json.Marshal(show.Episodes)
	if err != nil {
		t.Fatal(err)
	}
	for _, hidden := range []string{"art.example", "cdn.example", "private", "internal-id", "hidden.example"} {
		if strings.Contains(string(raw), hidden) {
			t.Errorf("leaked %q", hidden)
		}
	}
}

func TestRSSSummaryKeepsTopicsButDropsPublisherNavigation(t *testing.T) {
	const markup = `<p><a href="https://cdn.example/link">Download</a> | <a href="https://cdn.example/2">Video</a></p>
	<p>Timestamp list:<br><a href="https://cdn.example/list">https://cdn.example/list</a></p>
	<p>Transit news</p><p>Birds and <a href="https://example.org/bats">bats</a></p>
	<ul><li><a href="https://example.org/topic">Cloud cover</a></li><li>Forecast</li></ul>`
	show := testFeed(t, Source{}, archiveItem("Debrief", "2025-05-01", `<description><![CDATA[`+markup+`]]></description>`)+
		archiveItem("Long", "2025-04-01", `<description>`+strings.Repeat("été ", 180)+`</description>`))
	if got := show.Episodes[0].Summary; got != "Transit news · Birds and bats · Cloud cover · Forecast" {
		t.Fatalf("expected readable topics, got %q", got)
	}
	if got := show.Episodes[1].Summary; len(got) > 512 || !strings.HasSuffix(got, "été…") || strings.Contains(got, "�") {
		t.Fatalf("cut through the final word: %q", got)
	}
	assertTitles(t, Search([]*Show{show}, "birds cover", time.Now(), 0, 3), "Debrief")
}

func TestRSSIdentity(t *testing.T) {
	src := Source{ID: "a", URL: "https://one.example/feed"}
	item := `<item><title>Hello</title><guid>opaque</guid>` + rssAudio + `</item>`
	alt := strings.ReplaceAll(item, "show?sig=private", "updated")
	fallback := strings.Replace(item, "<guid>opaque</guid>", "", 1)
	show := testFeed(t, src, item+alt+fallback+fallback)
	if len(show.Episodes) != 2 {
		t.Fatalf("got %d after dedup", len(show.Episodes))
	}
	key := func(s Source, body string) string { return testFeed(t, s, body).Episodes[0].ID }
	id := show.Episodes[0].ID
	if !regexp.MustCompile(`^[a-f0-9]{64}$`).MatchString(id) || id != key(src, alt) ||
		id == show.Episodes[1].ID || id == key(Source{ID: "b", URL: src.URL}, item) ||
		id == key(Source{ID: src.ID, URL: src.URL + "2"}, item) {
		t.Fatal("unstable or unscoped identity")
	}
	if show.Episodes[1].ID != key(src, strings.NewReplacer("private", "rotated", "Hello", "Renamed").Replace(fallback)) {
		t.Fatal("signed URL rotation changed identity")
	}
}

func TestQueryKeyedEpisodesAndTransportLimits(t *testing.T) {
	item := func(link string) string {
		return `<item><title>Podcast</title><enclosure type="audio/mpeg" url="https://cdn.example.org/file?` + link + `"/></item>`
	}
	show := testFeed(t, Source{}, item("episode=1&amp;sig=abc")+item("sig=xyz&amp;episode=1")+item("episode=2")+item(strings.Repeat("a", 4097)))
	if len(show.Episodes) != 2 || !strings.HasSuffix(show.Episodes[1].AudioURL, "episode=2") {
		t.Fatal("query-keyed episodes collided, rotated, or an undeliverable URL was published")
	}
}

func TestRSSDeclaredMedia(t *testing.T) {
	for _, tc := range []struct {
		mime, want, duration string
		ms                   int64
	}{
		{"audio/mpeg", "audio/mpeg", "90", 90000},
		{"Audio/MP3", "audio/mpeg", "90:10", 5410000},
		{"audio/x-m4a", "audio/mp4", "-10", 0},
		{"audio/mp4", "audio/mp4", "1:60:00", 0},
		{"audio/mpeg", "audio/mpeg", "2147483647:10:25", 0},
		{"audio/ogg; codecs=opus", "audio/ogg", "9999999999999999999", 0},
	} {
		body := fmt.Sprintf(`<item><title>Test</title><itunes:duration>%s</itunes:duration><enclosure url="https://example.org/file" type="%s"/></item>`, tc.duration, tc.mime)
		e := testFeed(t, Source{ID: "test"}, body).Episodes[0]
		if e.MediaType != tc.want || e.DurationMS != tc.ms || e.HasArtwork {
			t.Errorf("%s: %+v", tc.mime, e)
		}
	}
}

func TestEpisodeWire(t *testing.T) {
	var e Episode
	if err := json.Unmarshal([]byte(`{"mediaType":"audio/mp4"}`), &e); err != nil {
		t.Fatal(err)
	}
	e.AudioURL, e.ArtworkURL = "https://hidden.example/audio",
		"https://hidden.example/art"
	raw, err := json.Marshal(e)
	if err != nil {
		t.Fatal(err)
	}
	wire := string(raw)
	if !strings.Contains(wire, `"mediaType":"audio/mp4"`) || strings.Contains(wire, "hidden.example") ||
		strings.Contains(wire, "durationMs") || strings.Contains(wire, "sizeBytes") {
		t.Fatalf("episode contract: %s", wire)
	}
}

func TestRSSLinkAndEnclosureBoundaries(t *testing.T) {
	for _, link := range []string{
		"http://user@pod.example/x",
		"https://pod.example/x#",
		"https://pod.example/a b",
		"https://pod.example:80/x",
		"https://pod.example:/x",
		"https:///x", "file:///x", "//pod.example/x",
		"https://localhost/x",
		"https://127.0.0.1/x",
		"https://[::1]/x",
		"https://pod..example/x",
		"https://foo.local/x",
	} {
		body := fmt.Sprintf(`<item><title>Bad</title><guid>bad</guid><enclosure type="audio/mpeg" url="%[1]s"/></item>
  <item><title>Good</title><guid>ok</guid><link>%[1]s</link><itunes:image href="%[1]s"/>%[2]s</item>`, link, rssAudio)
		show := testFeed(t, Source{}, body)
		if len(show.Episodes) != 1 || show.Episodes[0].Title != "Good" || show.Episodes[0].PageURL != "" ||
			show.Episodes[0].HasArtwork {
			t.Errorf("accepted unsafe URL %q", link)
		}
	}
	show := testFeed(t, Source{}, `<item><title>No type</title><enclosure url="https://pod.example/test.mp3"/></item>
 <item><title>Video</title><enclosure type="video/mp4" url="https://pod.example/test.mp3"/></item>
 <item><title>Good</title><link>https://cdn.example/show</link><description>Play https://cdn.example/show?sig=private</description>
 <enclosure type="audio/wav" url="https://pod.example/bad.wav"/><enclosure type="audio/mpeg" length="99999999999999999999999" url="https://cdn.example/show"/></item>`)
	if len(show.Episodes) != 1 {
		t.Fatalf("got %d playable", len(show.Episodes))
	}
	e := show.Episodes[0]
	if e.PageURL != "" || e.SizeBytes != 0 || e.Summary != "Play" {
		t.Fatalf("unsafe projection: %+v", e)
	}
}

func TestRSSRejectsIncompleteSnapshots(t *testing.T) {
	good := rssHead + `<item><title>Valid</title>` + rssAudio + `</item>`
	for name, raw := range map[string]string{
		"empty": rssHead + rssTail, "unsupported": rssHead + `<item><title>Not audio</title></item>` + rssTail,
		"truncated": good + `<item>`, "trailing": good + rssTail + `<rss/>`, "garbage": good + rssTail + `garbage`,
		"entity":          `<!DOCTYPE rss [<!ENTITY foo "bar">]>` + good + `<title>&foo;</title>` + rssTail,
		"unexpected root": `<feed>` + good + rssTail + `</feed>`, "two channels": good + `</channel><channel>` + rssTail,
		"field": good + `<title>` + strings.Repeat("x", 256<<10) + `<![CDATA[y]]></title>` + rssTail,
		"depth": good + strings.Repeat("<a>", 40) + strings.Repeat("</a>", 40) + rssTail,
		"items": good + strings.Repeat("<item/>", 4096) + rssTail,
		"raw":   good + rssTail + strings.Repeat(" ", 12<<20),
	} {
		t.Run(name, func(t *testing.T) {
			if show, err := ParseFeed(Source{}, []byte(raw), time.UTC); err == nil || show != nil {
				t.Fatal("published incomplete feed")
			}
		})
	}
}

func TestRSSArchive(t *testing.T) {
	var items strings.Builder
	notes := strings.Repeat("Words ", 1100)
	for i := range 678 {
		fmt.Fprintf(&items, `<item><title>Ep %d</title><guid>%d</guid><content:encoded><![CDATA[<p>%smarker%d</p>]]></content:encoded>%s</item>`, i, i, notes, i, rssAudio)
	}
	t.Logf("synthetic feed: %d bytes", len(rssHead)+items.Len()+len(rssTail))
	show := testFeed(t, Source{}, items.String())
	if len(show.Episodes) != 678 {
		t.Fatalf("indexed %d items", len(show.Episodes))
	}
	p := Search([]*Show{show}, "marker677", time.Time{}, 0, 5)
	assertTitles(t, p, "Ep 677")
	if strings.Contains(p.Results[0].Summary, "marker") {
		t.Fatal("full notes in summary")
	}
}

func TestRSSIndexBudgets(t *testing.T) {
	item := `<item><title>Long</title><guid>%d</guid><description>` + strings.Repeat("x", 17000) + ` tailword</description>` + rssAudio + `</item>`
	show := testFeed(t, Source{}, fmt.Sprintf(item, 0))
	assertTitles(t, Search([]*Show{show}, "tailword", time.Time{}, 0, 5), "")
	var raw strings.Builder
	raw.WriteString(rssHead)
	for i := range 513 {
		fmt.Fprintf(&raw, item, i)
	}
	raw.WriteString(rssTail)
	if raw.Len() >= 12<<20 {
		t.Fatal("index test exceeded raw budget")
	}
	if show, err := ParseFeed(Source{}, []byte(raw.String()), time.UTC); err == nil || show != nil {
		t.Fatal("published oversized index")
	}
}

func TestRSSSingleDocument(t *testing.T) {
	valid := rssHead + `<item><title>Episode</title>` + rssAudio + `</item>` + rssTail
	for _, bad := range []string{
		"<rss/>" + valid,
		strings.Replace(valid, `version="2.0"`, `version="1.0"`, 1),
		strings.Replace(valid, "<channel>", "<channel>garbage", 1),
	} {
		if show, err := ParseFeed(Source{}, []byte(bad), time.UTC); show != nil || err == nil {
			t.Errorf("accepted %q", bad)
		}
	}
}
