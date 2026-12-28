// Package prowlarr reads release metadata for one selected catalog album.
package prowlarr

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/netip"
	"net/url"
	"path"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/openmusicplayer/backend/internal/textfold"
)

// Offer contains no source, tracker, or acquisition identifiers.
type Offer struct {
	Title     string `json:"title"`
	Indexer   string `json:"indexer"`
	SizeBytes int64  `json:"sizeBytes"`
}

// Client is shared by all album lookups in the server process.
type Client struct {
	endpoint  string
	key       string
	indexers  []int32
	transport *http.Transport
	mu        sync.Mutex
	next      time.Time
}

func (*Client) String() string   { return "prowlarr.Client" }
func (*Client) GoString() string { return "prowlarr.Client" }

const (
	searchLimit      = 50
	maxResponseBytes = 1 << 20
	searchTimeout    = 6 * time.Second
)

var (
	errSelection   = errors.New("prowlarr: invalid album selection")
	errUnavailable = errors.New("prowlarr: release search unavailable")
	errLimited     = errors.New("prowlarr: release search rate limited")
	apiKey         = regexp.MustCompile(`^[A-Za-z0-9._-]{1,256}$`)
	basePath       = regexp.MustCompile(`^[/A-Za-z0-9_.-]*$`)
	errIndexers    = errors.New("prowlarr: invalid PROWLARR_INDEXER_IDS")
)

// NewFromEnv makes no network requests. A disabled integration returns nil, nil.
func NewFromEnv(getenv func(string) string) (*Client, error) {
	switch strings.ToLower(strings.TrimSpace(getenv("PROWLARR_ENABLED"))) {
	case "", "false", "0":
		return nil, nil
	case "true", "1":
	default:
		return nil, errors.New("prowlarr: invalid PROWLARR_ENABLED")
	}
	key := getenv("PROWLARR_API_KEY")
	if !apiKey.MatchString(key) {
		return nil, errors.New("prowlarr: invalid PROWLARR_API_KEY")
	}
	base := getenv("PROWLARR_URL")
	if !validBase(base) || strings.Contains(base, key) {
		return nil, errors.New("prowlarr: invalid PROWLARR_URL")
	}
	ids := getenv("PROWLARR_INDEXER_IDS")
	if len(ids) > 256 {
		return nil, errIndexers
	}
	var indexers []int32
	for value := range strings.SplitSeq(ids, ",") {
		value = strings.TrimSpace(value)
		id, err := strconv.ParseInt(value, 10, 32)
		if err != nil || id <= 0 || strconv.FormatInt(id, 10) != value || len(indexers) >= 16 || slices.Contains(indexers, int32(id)) {
			return nil, errIndexers
		}
		indexers = append(indexers, int32(id))
	}
	// Private HTTP/1 transport: no proxy, pooled GET replay or HTTP/2 debug
	// dumps of the credential header. RoundTrip never follows redirects.
	transport := &http.Transport{Protocols: new(http.Protocols), DisableKeepAlives: true, MaxResponseHeaderBytes: 32 << 10}
	transport.Protocols.SetHTTP1(true)
	return &Client{
		endpoint: strings.TrimSuffix(base, "/") + "/api/v1/search",
		key:      key, indexers: indexers, transport: transport,
	}, nil
}

func validBase(raw string) bool {
	if len(raw) > 2048 || strings.ContainsAny(raw, `?#%\`) {
		return false
	}
	u, err := url.Parse(raw)
	if err != nil || u.Hostname() == "" || u.User != nil || strings.HasSuffix(u.Host, ":") || !basePath.MatchString(u.Path) {
		return false
	}
	if port := u.Port(); port != "" {
		if n, err := strconv.ParseUint(port, 10, 16); err != nil || n == 0 {
			return false
		}
	}
	if prefix := strings.TrimSuffix(u.Path, "/"); prefix != "" && path.Clean(prefix) != prefix {
		return false
	}
	ip, _ := netip.ParseAddr(u.Hostname())
	return u.Scheme == "https" || u.Scheme == "http" && (ip.IsLoopback() || strings.EqualFold(u.Hostname(), "localhost"))
}

// Carry cancellation and deadlines, not the incoming account or HTTP trace hooks.
type privateContext struct{ context.Context }

func (privateContext) Value(any) any { return nil }

// Offers runs one keyword search, only for a selected album's catalog metadata.
// Reuse one Client across requests so callers share the in-flight and rate limits.
func (c *Client) Offers(ctx context.Context, artist, album string) ([]Offer, bool, error) {
	if c == nil || c.transport == nil {
		return nil, true, errUnavailable
	}
	if err := ctx.Err(); err != nil {
		return nil, true, err
	}
	if !c.safeText(artist, 256) || !c.safeText(album, 256) {
		return nil, false, errSelection
	}
	artistWords, albumWords := textfold.Words(artist), textfold.Words(album)
	if artistWords == "" || albumWords == "" {
		return nil, false, errSelection
	}
	if !c.mu.TryLock() {
		return nil, true, errLimited
	}
	defer c.mu.Unlock()
	if time.Now().Before(c.next) {
		return nil, true, errLimited
	}
	ctx, cancel := context.WithTimeout(ctx, searchTimeout)
	defer cancel()
	params := url.Values{
		"query": {strings.TrimSpace(artist) + " " + strings.TrimSpace(album)},
		"type":  {"search"}, "categories": {"3000"},
		"limit": {strconv.Itoa(searchLimit)}, "offset": {"0"},
	}
	for _, id := range c.indexers {
		params.Add("indexerIds", strconv.Itoa(int(id)))
	}
	req, err := http.NewRequestWithContext(privateContext{ctx}, http.MethodGet, c.endpoint+"?"+params.Encode(), nil)
	if err != nil {
		return nil, true, errUnavailable
	}
	req.Header.Set("X-Api-Key", c.key)
	req.Header.Set("Accept", "application/json")
	resp, err := c.transport.RoundTrip(req)
	c.next = time.Now().Add(time.Second)
	if err != nil {
		return nil, true, providerError(ctx)
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode == http.StatusServiceUnavailable {
		c.next = time.Now().Add(backoff(resp.Header.Get("Retry-After")))
		return nil, true, errLimited
	}
	if resp.StatusCode != http.StatusOK || resp.ContentLength > maxResponseBytes {
		return nil, true, errUnavailable
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxResponseBytes+1))
	if err != nil || len(data) > maxResponseBytes || ctx.Err() != nil {
		return nil, true, providerError(ctx)
	}
	offers, partial, err := c.decodeOffers(data, artistWords, albumWords)
	if ctx.Err() != nil {
		return nil, true, ctx.Err()
	}
	return offers, partial, err
}

// Bound the hold even for a malformed upstream or an overflowing seconds field.
func backoff(value string) time.Duration {
	const maximum = 24 * time.Hour
	value = strings.TrimSpace(value)
	if value != "" && strings.Trim(value, "0123456789") == "" {
		secs, err := strconv.ParseUint(value, 10, 32)
		if err != nil {
			return maximum
		}
		return min(maximum, max(time.Second, time.Duration(secs)*time.Second))
	}
	if date, err := http.ParseTime(value); err == nil {
		return min(maximum, max(time.Second, time.Until(date)))
	}
	return time.Minute
}

// Transport failures can include the URL or reflected credentials.
func providerError(ctx context.Context) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	return errUnavailable
}
