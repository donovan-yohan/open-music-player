package podcast

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/openmusicplayer/backend/internal/logger"
)

const sourceFixture = `[{"type":"rss","id":"night","url":"https://radio.example.org/show","aliases":["nf"]}]`
const feedFixture = `<rss version="2.0"><channel><title>Night Frequencies</title>
<image><url>https://cdn.example.org/show.png</url></image>
<item><guid>publisher-id-123</guid><pubDate>Fri, 12 Jun 2026 00:00:00 GMT</pubDate>
<title>NF42: Country Roads</title><description>Notes about a broken bridge</description>
<enclosure type="audio/mpeg" length="241591910" url="https://cdn.example.org/archive.mp3?hidden=signed"/></item>
</channel></rss>`

func podcastFixture(t *testing.T, transport roundTrip) *Service {
	t.Helper()
	s, err := Configure(sourceFixture, time.UTC)
	if err != nil {
		t.Fatal(err)
	}
	s.client.Transport = transport
	return s
}

func originReply(r *http.Request, kind, data string) *http.Response {
	return &http.Response{Request: r, StatusCode: 200, Header: http.Header{"Content-Type": {kind}}, Body: io.NopCloser(strings.NewReader(data)), ContentLength: int64(len(data))}
}

func TestPodcastSiteRefreshAndSearchStaySeparate(t *testing.T) {
	var calls []string
	rss := feedFixture
	s := podcastFixture(t, func(r *http.Request) (*http.Response, error) {
		calls = append(calls, r.URL.String())
		switch r.URL.String() {
		case "https://radio.example.org/show":
			return originReply(r, "text/html; charset=utf-8", `<html><head><link href="http://rss.example.org/home" rel="alternate" type="application/rss+xml"></head><body></body></html>`), nil
		case "https://rss.example.org/home":
			return originReply(r, "application/rss+xml", rss), nil
		default:
			t.Fatalf("unexpected URL: %s", r.URL)
			return nil, errFetch
		}
	})
	now := time.Date(2026, 12, 25, 0, 0, 0, 0, time.UTC)
	if page := s.Page("", now, 0, 10); !page.Enabled || !page.Partial || len(page.Results) != 0 {
		t.Fatal("cold feed reported as ready")
	}
	for range 2 {
		if !s.refresh(t.Context(), 0) {
			t.Fatal("could not load site alternate")
		}
	}
	page := s.Page("nf june", now, 0, 5)
	if !page.Enabled || !page.ShowMatch || page.Partial || len(page.Results) != 1 || page.Results[0].Title != "NF42: Country Roads" {
		t.Fatalf("bad results: %+v", page)
	}
	data, _ := json.Marshal(page)
	for _, private := range []string{"publisher-id-123", "cdn.example.org", "rss.example.org", "signed"} {
		if strings.Contains(string(data), private) {
			t.Fatalf("internal field %s exposed", private)
		}
	}
	if len(s.Page("broken bridge", now, 0, 10).Results) != 1 || len(calls) != 4 {
		t.Fatalf("search contacted publisher or lost notes: %v", calls)
	}
	rss = `<rss><channel>`
	if s.refresh(t.Context(), 0) {
		t.Fatal("published malformed response")
	}
	fallback := s.Page("", now, 0, 5)
	if !fallback.Partial || len(fallback.Results) != 1 || fallback.Results[0].ID != page.Results[0].ID {
		t.Fatal("last good snapshot lost")
	}
	rss = strings.Replace(feedFixture, "Country Roads", "Night drive", 1)
	if !s.refresh(t.Context(), 0) {
		t.Fatal("could not refresh")
	}
	updated := s.Page("", now, 0, 5)
	if updated.Partial || len(updated.Results) != 1 || updated.Results[0].ID != page.Results[0].ID || updated.Results[0].Title != "NF42: Night drive" {
		t.Fatal("correction duplicated or lost")
	}
}

func TestRefreshValidatorsStayWithTheAcceptedFeedURL(t *testing.T) {
	const endpoint = "https://feeds.example.org/latest.xml"
	const modified = "Wed, 23 Dec 2026 01:32:59 GMT"
	const tag = `"last-accepted"`
	pass := 0
	s := podcastFixture(t, func(r *http.Request) (*http.Response, error) {
		res := originReply(r, "application/rss+xml", feedFixture)
		conditional := r.Header.Get("If-None-Match") != "" || r.Header.Get("If-Modified-Since") != ""
		if r.URL.String() != endpoint {
			if conditional {
				t.Fatal("validator leaked to redirect or website")
			}
			if r.URL.Host == "radio.example.org" {
				res.StatusCode = http.StatusFound
				res.Header.Set("Location", endpoint)
			} else {
				res.StatusCode = http.StatusNotModified
			}
			return res, nil
		}
		if pass == 0 && conditional || pass > 0 && (r.Header.Get("If-None-Match") != tag || r.Header.Get("If-Modified-Since") != modified) {
			t.Fatalf("incorrect validation at step %d", pass)
		}
		switch pass {
		case 0:
			res.Header.Set("ETag", tag)
			res.Header.Set("Last-Modified", modified)
		case 1:
			res = originReply(r, "application/rss+xml", "<rss>")
			res.Header.Set("ETag", `"not-accepted"`)
		case 2:
			res.StatusCode = http.StatusNotModified
		case 3:
			res.StatusCode = http.StatusFound
			res.Header.Set("Location", "https://another.example.org/data")
		}
		return res, nil
	})
	for i, ok := range []bool{true, false, true, false} {
		pass = i
		if s.refresh(t.Context(), 0) != ok {
			t.Fatalf("wrong refresh result at step %d", i)
		}
		page := s.Page("", time.Now(), 0, 5)
		if page.Partial == ok || len(page.Results) != 1 {
			t.Fatalf("lost snapshot or stale state at step %d", i)
		}
	}
}

func TestSiteDiscoveryUsesFirstBaseHrefAfterRedirect(t *testing.T) {
	const page = "https://site.example.org/shows/night/index.html"
	const feed = "https://site.example.org/shows/feeds/night.xml"
	s := podcastFixture(t, func(r *http.Request) (*http.Response, error) {
		switch r.URL.String() {
		case "https://radio.example.org/show":
			res := originReply(r, "text/html", "")
			res.StatusCode = http.StatusFound
			res.Header.Set("Location", page)
			return res, nil
		case page:
			return originReply(r, "text/html", `<head><base target="_blank">
				<link rel="alternate" type="application/rss+xml" href="night.xml">
				<base href="../feeds/"><base href="/ignored/">
				<link rel="alternate" type="application/rss+xml" href="`+feed+`"></head>`), nil
		case feed:
			return originReply(r, "application/rss+xml", feedFixture), nil
		default:
			t.Fatalf("unexpected URL: %s", r.URL)
			return nil, errFetch
		}
	})
	if !s.refresh(t.Context(), 0) {
		t.Fatalf("expected both alternates to resolve to %s", feed)
	}
}

func TestSiteDiscoveryNeverCrawlsOrGuesses(t *testing.T) {
	for _, head := range []string{
		`<link type="application/rss+xml" rel="alternate" href="feed"><base href="https://127.0.0.1/">`,
		`<a href="https://example.org/feed">rss</a>`,
		`<link type="application/rss+xml" rel="alternate" href="https://127.0.0.1/feed">`,
		`<link type="application/rss+xml" rel="alternate" href="/first"><link rel="alternate" type="application/rss+xml" href="/second">`,
	} {
		calls := 0
		s := podcastFixture(t, func(r *http.Request) (*http.Response, error) {
			calls++
			return originReply(r, "text/html", "<html><head>"+head+"</head></html>"), nil
		})
		if s.refresh(t.Context(), 0) || calls != 1 {
			t.Errorf("admitted ambiguous or private source, %d calls", calls)
		}
	}
}

func TestBrokenFeedDoesNotHoldPeerOrOutliveShutdown(t *testing.T) {
	res, err := Configure(strings.TrimSuffix(sourceFixture, "]")+`,{"type":"rss","id":"slow","url":"https://slow.example.org/rss"}]`, time.UTC)
	if err != nil {
		t.Fatal(err)
	}
	var calls atomic.Int32
	res.client.Transport = roundTrip(func(r *http.Request) (*http.Response, error) {
		calls.Add(1)
		if r.URL.Host == "slow.example.org" {
			<-r.Context().Done()
			return nil, r.Context().Err()
		}
		return originReply(r, "application/rss+xml", feedFixture), nil
	})
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	done := make(chan struct{})
	var events strings.Builder
	log := logger.New(&logger.Config{Output: &events})
	go func() { res.Run(ctx, log); close(done) }()
	deadline := time.Now().Add(3 * time.Second)
	for {
		page := res.Page("", time.Now(), 0, 10)
		if calls.Load() == 2 && len(page.Results) == 1 && page.Partial {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("healthy feed not published while peer stalled")
		}
		time.Sleep(time.Millisecond)
	}
	cancel()
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("feed loop did not stop")
	}
	var event logger.Entry
	if err := json.Unmarshal([]byte(events.String()), &event); err != nil || event.Message != "Podcast feed indexed" ||
		event.Fields["source_number"] != float64(1) || event.Fields["episodes"] != float64(1) || len(event.Fields) != 2 {
		t.Fatal("expected just the configured position and searchable episode count for the healthy feed")
	}
	for _, private := range []string{"night", "slow", "example.org", "archive.mp3", "publisher-id-123", "broken bridge"} {
		if strings.Contains(events.String(), private) {
			t.Fatal("feed details leaked into the refresh log")
		}
	}
}

func TestPodcastMediaFromIndexOnly(t *testing.T) {
	for _, tc := range []struct {
		name, kind, body string
		length           int64
		ok               bool
	}{
		{"declared size differs from feed", "audio/mpeg", "ID3sample123", 12, true},
		{"chunked", "application/octet-stream", "ID3sample123", -1, true},
		{"too large", "audio/mpeg", "ID3sample123", maxAudio + 1, false},
		{"empty", "audio/mpeg", "", 0, false},
		{"fake media", "audio/mpeg", "<html>log in</html>", 19, false},
		{"login page", "text/html", "ID3sample123", 12, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			media := 0
			s := podcastFixture(t, func(r *http.Request) (*http.Response, error) {
				if r.URL.Host == "radio.example.org" {
					return originReply(r, "application/rss+xml", feedFixture), nil
				}
				if r.URL.String() != "https://cdn.example.org/archive.mp3?hidden=signed" || r.Header.Get("Accept-Encoding") != "identity" || r.Header.Get("Authorization") != "" {
					t.Fatal("unexpected publisher request")
				}
				media++
				reply := originReply(r, tc.kind, tc.body)
				reply.ContentLength = tc.length
				return reply, nil
			})
			if !s.refresh(t.Context(), 0) {
				t.Fatal("missing fixture")
			}
			id := s.Page("", time.Now(), 0, 5).Results[0].ID
			called := false
			send := func(mime string, length int64, r io.Reader) error {
				called = true
				b, err := io.ReadAll(r)
				if err != nil || mime != "audio/mpeg" || length != 12 || string(b) != "ID3sample123" {
					return fmt.Errorf("bad response %s %d", mime, length)
				}
				return nil
			}
			if s.Transfer(t.Context(), "https://another.example.org/media", false, send) != ErrMissing || media != 0 {
				t.Fatal("unlisted transfer accepted")
			}
			err := s.Transfer(t.Context(), id, false, send)
			if media != 1 || called != tc.ok || (err == nil) != tc.ok {
				t.Fatalf("wrong delivery: calls=%d sent=%t err=%v", media, called, err)
			}
		})
	}
}
