package podcast

import (
	"context"
	"io"
	"mime"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"sync"
	"time"

	"golang.org/x/net/html"

	"github.com/openmusicplayer/backend/internal/logger"
)

const (
	feedAccept = "application/rss+xml, application/xml, text/xml, text/html"
)

type feedState struct {
	show  *Show
	stamp feedStamp
	stale bool
}

type Service struct {
	client    *http.Client
	location  *time.Location
	sources   []Source
	refreshes chan struct{}
	transfers chan struct{}
	images    chan struct{}

	mu    sync.RWMutex
	feeds []feedState
}

// Configure admits only sources from server configuration, never a search or
// media request. With no configuration there is no background work.
func Configure(raw string, location *time.Location) (*Service, error) {
	sources, err := sourcesFromJSON(raw)
	if err != nil || len(sources) == 0 {
		return nil, err
	}
	if location == nil {
		location = time.UTC
	}
	return &Service{
		client: publicClient(), location: location, sources: sources,
		feeds: make([]feedState, len(sources)), refreshes: make(chan struct{}, 2),
		transfers: make(chan struct{}, 4), images: make(chan struct{}, 8),
	}, nil
}

// Run one refresh loop per configured feed. Slow or broken feeds don't delay
// publication of their peers. A bad response never replaces a good snapshot.
func (s *Service) Run(ctx context.Context, log *logger.Logger) {
	var wg sync.WaitGroup
	for i := range s.sources {
		wg.Go(func() {
			var reported, healthy bool
			for ctx.Err() == nil {
				delay := 30 * time.Minute
				ok := s.refresh(ctx, i)
				if !ok {
					delay = 5 * time.Minute
				}
				if !reported || healthy != ok {
					if ok {
						s.mu.RLock()
						count := len(s.feeds[i].show.Episodes)
						s.mu.RUnlock()
						log.Info(ctx, "Podcast feed indexed", map[string]any{"source_number": i + 1, "episodes": count})
					} else if ctx.Err() == nil {
						log.Warn(ctx, "Podcast feed refresh failed", map[string]any{"source_number": i + 1})
					}
					reported, healthy = true, ok
				}
				select {
				case <-ctx.Done():
					return
				case <-time.After(delay):
				}
			}
		})
	}
	wg.Wait()
	s.client.CloseIdleConnections()
}

func (s *Service) refresh(ctx context.Context, i int) bool {
	select {
	case s.refreshes <- struct{}{}:
		defer func() { <-s.refreshes }()
	case <-ctx.Done():
		return false
	}
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	s.mu.RLock()
	previous := s.feeds[i]
	s.mu.RUnlock()
	source := s.sources[i]
	next, err := s.fetchFeed(ctx, source, source.URL, previous, true)
	s.mu.Lock()
	defer s.mu.Unlock()
	if err != nil || ctx.Err() != nil || next.show == nil {
		s.feeds[i].stale = true
		return false
	}
	s.feeds[i] = next
	return true
}

func (s *Service) fetchFeed(ctx context.Context, source Source, target string, previous feedState, discover bool) (feedState, error) {
	res, err := get(ctx, s.client, target, feedAccept, previous.stamp)
	if err != nil {
		return feedState{}, err
	}
	defer res.Body.Close()
	if res.StatusCode == http.StatusNotModified {
		previous.stale = false
		return previous, nil
	}
	kind, _, _ := mime.ParseMediaType(res.Header.Get("Content-Type"))
	if kind == "text/html" || kind == "application/xhtml+xml" {
		if !discover {
			return feedState{}, errFetch
		}
		alternate := feedLink(res.Request.URL, io.LimitReader(res.Body, 512<<10))
		if alternate == "" {
			return feedState{}, errFetch
		}
		return s.fetchFeed(ctx, source, alternate, previous, false)
	}
	if res.ContentLength > rssByteLimit {
		return feedState{}, errFetch
	}
	data, err := io.ReadAll(io.LimitReader(res.Body, rssByteLimit+1))
	if err != nil || len(data) > rssByteLimit {
		return feedState{}, errFetch
	}
	show, err := ParseFeed(source, data, s.location)
	if err != nil {
		return feedState{}, err
	}
	return feedState{show: show, stamp: stampOf(res)}, nil
}

// Accept one unambiguous RSS alternate in the document head. Never crawl the
// body, interpret scripts or probe guessed endpoints. Some publishers still
// advertise HTTP links; only try the HTTPS form, never fall back to plaintext.
func feedLink(base *url.URL, r io.Reader) string {
	z := html.NewTokenizer(r)
	var hrefs []string
	baseSeen := false
head:
	for {
		switch z.Next() {
		case html.ErrorToken:
			return ""
		case html.EndTagToken:
			if tag, _ := z.TagName(); string(tag) == "head" {
				break head
			}
		case html.StartTagToken, html.SelfClosingTagToken:
			t := z.Token()
			if t.Data == "body" {
				break head
			}
			if t.Data == "base" && !baseSeen {
				for _, a := range t.Attr {
					if a.Key != "href" {
						continue
					}
					resolved, err := base.Parse(strings.TrimSpace(a.Val))
					if err != nil {
						return ""
					}
					base, baseSeen = resolved, true
					break
				}
			}
			if t.Data != "link" {
				continue
			}
			var rel, kind, href string
			for _, a := range t.Attr {
				switch a.Key {
				case "rel":
					rel = strings.ToLower(a.Val)
				case "type":
					kind, _, _ = mime.ParseMediaType(a.Val)
				case "href":
					href = strings.TrimSpace(a.Val)
				}
			}
			if kind != "application/rss+xml" || !slices.Contains(strings.Fields(rel), "alternate") || href == "" {
				continue
			}
			hrefs = append(hrefs, href)
		}
	}

	// A base can follow the links it applies to. Compare only resolved URLs.
	var link string
	for _, href := range hrefs {
		u, err := base.Parse(href)
		if err != nil {
			return ""
		}
		if u.Scheme == "http" {
			u.Scheme = "https"
		}
		target := u.String()
		if !allowedURL(target) || link != "" && link != target {
			return ""
		}
		link = target
	}
	return link
}

func (s *Service) Enabled() bool { return s != nil && len(s.feeds) > 0 }

func (s *Service) Page(query string, now time.Time, offset, limit int) Page {
	if !s.Enabled() {
		return Page{Results: []Episode{}}
	}
	s.mu.RLock()
	shows := make([]*Show, 0, len(s.feeds))
	partial := false
	for _, feed := range s.feeds {
		partial = partial || feed.show == nil || feed.stale
		if feed.show != nil {
			shows = append(shows, feed.show)
		}
	}
	s.mu.RUnlock()
	page := Search(shows, query, now.In(s.location), offset, limit)
	page.Enabled, page.Partial = true, partial
	return page
}
