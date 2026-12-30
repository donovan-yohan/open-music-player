// Package slskd reads audio listing metadata for one selected catalog recording.
package slskd

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/netip"
	"net/url"
	"path"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	"golang.org/x/text/unicode/norm"

	"github.com/openmusicplayer/backend/internal/catalog"
)

const canceledState = "Cancelled" //nolint:misspell // slskd wire value

// Share one Client across all accounts to enforce admission through cleanup.
type Client struct {
	*settings
	transport *http.Transport
	mu        sync.Mutex
	next      time.Time
}

type settings struct{ endpoint, key string }

type searchStatus struct {
	ID, SearchText, State    string
	IsComplete               bool
	EndedAt                  time.Time
	FileCount, ResponseCount int
	Responses                json.RawMessage
}

func (*Client) String() string   { return "slskd.Client" }
func (*Client) GoString() string { return "slskd.Client" }

var (
	errUnavailable = errors.New("slskd: search unavailable")
	errLimited     = errors.New("slskd: search rate limited")
	errMissing     = errors.New("slskd: search not found")
	apiKey         = regexp.MustCompile(`^[A-Za-z0-9._-]{16,255}$`)
	basePath       = regexp.MustCompile(`^[/A-Za-z0-9_.-]*$`)
	hostLabel      = regexp.MustCompile(`^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$`)
)

func NewFromEnv(getenv func(string) string) (*Client, error) {
	switch getenv("SOUNDQ_SLSKD_ENABLED") {
	case "", "false", "0":
		return nil, nil
	case "true", "1":
	default:
		return nil, errors.New("slskd: invalid SOUNDQ_SLSKD_ENABLED")
	}
	key := getenv("SOUNDQ_SLSKD_API_KEY")
	if !apiKey.MatchString(key) {
		return nil, errors.New("slskd: invalid SOUNDQ_SLSKD_API_KEY")
	}
	base := getenv("SOUNDQ_SLSKD_URL")
	if !validBase(base) || strings.Contains(strings.ToLower(base), strings.ToLower(key)) {
		return nil, errors.New("slskd: invalid SOUNDQ_SLSKD_URL")
	}
	// Direct HTTP/1 RoundTrip avoids proxies, redirects, pooled retries and HTTP/2 header tracing.
	transport := &http.Transport{Protocols: new(http.Protocols), DisableKeepAlives: true, MaxResponseHeaderBytes: 32 << 10, TLSHandshakeTimeout: 3 * time.Second}
	transport.Protocols.SetHTTP1(true)
	return &Client{settings: &settings{endpoint: strings.TrimSuffix(base, "/") + "/api/v0/searches", key: key}, transport: transport}, nil
}

func validBase(raw string) bool {
	if len(raw) > 2048 || strings.ContainsAny(raw, `?#%\`) {
		return false
	}
	u, err := url.Parse(raw)
	if err != nil || u.User != nil || u.Hostname() == "" || strings.HasSuffix(u.Host, ":") || !basePath.MatchString(u.Path) {
		return false
	}
	if port := u.Port(); port != "" {
		if n, err := strconv.ParseUint(port, 10, 16); err != nil || n == 0 {
			return false
		}
	}
	if prefix := strings.TrimSuffix(u.Path, "/"); prefix != "" && (prefix == "/" || path.Clean(prefix) != prefix) {
		return false
	}
	host := u.Hostname()
	if strings.HasPrefix(u.Host, "[") {
		ip, err := netip.ParseAddr(host)
		if err != nil || !ip.Is6() {
			return false
		}
	} else {
		if len(host) > 253 {
			return false
		}
		for part := range strings.SplitSeq(host, ".") {
			if !hostLabel.MatchString(part) {
				return false
			}
		}
	}
	return u.Scheme == "https" || u.Scheme == "http" && (host == "127.0.0.1" || host == "::1")
}

// Preserve deadlines and cancellation without exposing headers to caller traces.
type privateContext struct{ context.Context }

func (privateContext) Value(any) any { return nil }

func (c *Client) Search(ctx context.Context, song catalog.Record) ([]Listing, bool, error) {
	return c.search(ctx, song, 6*time.Second)
}

func (c *Client) search(ctx context.Context, song catalog.Record, collect time.Duration) (items []Listing, partial bool, err error) {
	if c == nil || c.transport == nil {
		return []Listing{}, true, errUnavailable
	}
	if ctx.Err() != nil {
		return []Listing{}, true, ctx.Err()
	}
	if !Eligible(song) {
		return []Listing{}, false, catalog.ErrInvalid
	}
	query := strings.TrimSpace(song.Artist) + " " + strings.TrimSpace(song.Title)
	if strings.Contains(strings.ToLower(norm.NFKC.String(query)), strings.ToLower(c.key)) {
		return []Listing{}, false, catalog.ErrInvalid
	}
	if !c.mu.TryLock() {
		return []Listing{}, true, errLimited
	}
	defer c.mu.Unlock()
	if time.Now().Before(c.next) {
		return []Listing{}, true, errLimited
	}
	ctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	id := uuid.NewString()
	body, _ := json.Marshal(map[string]any{
		// slskd 0.26.2 passes this value to Soulseek.NET in milliseconds.
		"id": id, "searchText": query, "searchTimeout": (5 * time.Second).Milliseconds(),
		"responseLimit": responseLimit, "fileLimit": fileLimit,
	})
	own := "/" + id
	cutoff := time.Now().Add(collect)
	confirmed, finished, stopped := false, false, false
	defer func() {
		if !finished && !stopped {
			c.stopSearch(own, confirmed)
		}
		if deleteErr := c.cleanup(http.MethodDelete, own); deleteErr != nil && !errors.Is(deleteErr, errMissing) {
			partial = true
		}
		c.next = time.Now().Add(time.Second)
		if errors.Is(err, errLimited) {
			c.next = time.Now().Add(time.Minute)
		}
		if searchErr := ctx.Err(); searchErr != nil {
			items, partial, err = []Listing{}, true, searchErr
		}
	}()
	method, suffix := http.MethodPost, ""
	for {
		var status searchStatus
		if err := c.request(ctx, method, suffix, body, &status); err != nil {
			return []Listing{}, true, err
		}
		if status.ID != id || status.SearchText != query {
			return []Listing{}, true, errUnavailable
		}
		confirmed = true
		finished = status.IsComplete && !status.EndedAt.IsZero()
		switch status.State {
		case "Requested", "Queued", "InProgress", "None":
			if status.IsComplete || !status.EndedAt.IsZero() {
				return []Listing{}, true, errUnavailable
			}
			// The daemon resets its idle timer for every peer. Stop a busy
			// search early enough to read its final responses before our deadline.
			if !stopped && method == http.MethodGet && status.ResponseCount > 0 && !time.Now().Before(cutoff) {
				if err := c.request(ctx, http.MethodPut, own, nil, nil); err != nil {
					return []Listing{}, true, err
				}
				stopped = true
			}
		case "Completed, " + canceledState:
			if !stopped {
				return []Listing{}, true, errUnavailable
			}
			fallthrough
		case "Completed", "Completed, TimedOut", "Completed, ResponseLimitReached", "Completed, FileLimitReached":
			// SearchService saves Completed before the final responses and EndedAt.
			if finished && method == http.MethodGet {
				var responses []response
				if json.Unmarshal(status.Responses, &responses) != nil || responses == nil {
					return []Listing{}, true, errUnavailable
				}
				items, partial = listings(song, responses)
				truncated := strings.HasSuffix(status.State, "LimitReached") || status.FileCount >= fileLimit || status.ResponseCount >= responseLimit
				return items, partial || truncated || stopped, nil
			}
		default:
			return []Listing{}, true, errUnavailable
		}
		if method == http.MethodGet {
			select {
			case <-ctx.Done():
				return []Listing{}, true, ctx.Err()
			case <-time.After(250 * time.Millisecond):
			}
		}
		method, suffix, body = http.MethodGet, own+"?includeResponses=true", nil
	}
}

// An interrupted POST can still reach slskd after the first stop returns 404.
// Recheck only that UUID, never the search text. Reserve the last second of
// the four-second cleanup budget for the final stop and an independent delete.
func (c *Client) stopSearch(own string, confirmed bool) {
	start := time.Now()
	for _, at := range [...]time.Duration{0, 50, 150, 400, 1000, 2000, 3000} {
		time.Sleep(time.Until(start.Add(at * time.Millisecond)))
		err := c.cleanup(http.MethodPut, own)
		if confirmed || !errors.Is(err, errMissing) {
			return
		}
	}
}

func (c *Client) cleanup(method, own string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	return c.request(ctx, method, own, nil, nil)
}

func (c *Client) request(ctx context.Context, method, suffix string, body []byte, status *searchStatus) error {
	req, err := http.NewRequestWithContext(privateContext{ctx}, method, c.endpoint+suffix, bytes.NewReader(body))
	if err != nil {
		return errUnavailable
	}
	req.Header.Set("X-API-Key", c.key)
	req.Header.Set("Accept", "application/json")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.transport.RoundTrip(req)
	if err != nil {
		return errUnavailable
	}
	defer resp.Body.Close()
	if resp.StatusCode == 429 || resp.StatusCode == 503 {
		return errLimited
	}
	if status == nil {
		if resp.StatusCode == http.StatusNotFound {
			return errMissing
		}
		if resp.StatusCode == http.StatusNoContent || resp.StatusCode == http.StatusOK {
			return nil
		}
		return errUnavailable
	}
	const limit = 1 << 20
	if resp.StatusCode != http.StatusOK || resp.ContentLength > limit {
		return errUnavailable
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil || len(data) > limit || !utf8.Valid(data) || json.Unmarshal(data, status) != nil {
		return errUnavailable
	}
	return nil
}
