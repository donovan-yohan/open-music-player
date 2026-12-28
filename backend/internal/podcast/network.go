package podcast

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"
	"unicode"

	"github.com/openmusicplayer/backend/internal/publicnet"
)

var (
	errFetch = errors.New("podcast origin unavailable")
	domain   = regexp.MustCompile(`^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$`)
)

// This is the preflight. The address used by every new connection, including
// redirects to a publisher's CDN, is checked and pinned by publicnet.DialHTTPS.
func allowedURL(raw string) bool { return parsePublicURL(raw, false) != nil }

func parsePublicURL(raw string, upgrade bool) *url.URL {
	if len(raw) > 4096 || strings.ContainsAny(raw, "#\\") || strings.IndexFunc(raw, unicode.IsSpace) >= 0 {
		return nil
	}
	u, err := url.Parse(raw)
	if err != nil || u.User != nil || u.Opaque != "" || strings.HasSuffix(u.Host, ":") || u.Port() != "" && u.Port() != "443" {
		return nil
	}
	if upgrade && u.Scheme == "http" {
		u.Scheme = "https"
	}
	host := strings.ToLower(u.Hostname())
	if u.Scheme != "https" || len(host) > 253 || !domain.MatchString(host) ||
		strings.HasSuffix(host, ".local") || strings.HasSuffix(host, ".localhost") || strings.HasSuffix(host, ".internal") {
		return nil
	}
	u.Host = host
	if len(u.String()) > 4096 {
		return nil
	}
	return u
}

func publicClient() *http.Client {
	return &http.Client{
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, addr string) (net.Conn, error) {
				host, port, err := net.SplitHostPort(addr)
				if err != nil || port != "443" {
					return nil, errFetch
				}
				return publicnet.DialHTTPS(ctx, host)
			},
			TLSHandshakeTimeout:    8 * time.Second,
			ResponseHeaderTimeout:  15 * time.Second,
			MaxResponseHeaderBytes: 64 << 10,
			IdleConnTimeout:        time.Minute,
			MaxIdleConns:           12,
		},
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) > 12 || !allowedURL(req.URL.String()) {
				return errFetch
			}
			req.Header.Del("Referer")
			return nil
		},
	}
}

// Revalidate only the exact XML representation that produced a good snapshot.
// Neither a website, an intermediate redirect, nor a new feed inherits its tags.
type feedStamp struct{ target, etag, modified string }

var entityTag = regexp.MustCompile(`^(W/)?"[!#-~]{0,512}"$`)

func stampOf(res *http.Response) feedStamp {
	v := feedStamp{target: res.Request.URL.String()}
	if tag := res.Header.Get("ETag"); entityTag.MatchString(tag) {
		v.etag = tag
	}
	if date, err := http.ParseTime(res.Header.Get("Last-Modified")); err == nil {
		v.modified = date.UTC().Format(http.TimeFormat)
	}
	return v
}

func (v feedStamp) apply(req *http.Request) {
	req.Header.Del("If-None-Match")
	req.Header.Del("If-Modified-Since")
	if req.URL.String() == v.target {
		if v.etag != "" {
			req.Header.Set("If-None-Match", v.etag)
		}
		if v.modified != "" {
			req.Header.Set("If-Modified-Since", v.modified)
		}
	}
}

func get(ctx context.Context, client *http.Client, target, accept string, previous feedStamp) (*http.Response, error) {
	if !allowedURL(target) {
		return nil, errFetch
	}
	// Always build a fresh request. Do not forward bearer, cookies, Range, or
	// any other caller-controlled headers to the feed or media host.
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, target, nil)
	if err != nil {
		return nil, errFetch
	}
	req.Header.Set("Accept", accept)
	req.Header.Set("User-Agent", "SoundQ/1.0 (podcast reader)")
	if accept != feedAccept {
		req.Header.Set("Accept-Encoding", "identity")
	}
	reader := *client
	conditional := accept == feedAccept && (previous.etag != "" || previous.modified != "")
	if conditional {
		previous.apply(req)
		reader.CheckRedirect = func(next *http.Request, via []*http.Request) error {
			if err := client.CheckRedirect(next, via); err != nil {
				return err
			}
			previous.apply(next)
			return nil
		}
	}
	res, err := reader.Do(req)
	if err != nil {
		return nil, errFetch
	}
	if conditional && res.StatusCode == http.StatusNotModified && res.Request.URL.String() == previous.target {
		return res, nil
	}
	if res.StatusCode != http.StatusOK || res.Header.Get("Content-Range") != "" || (res.Header.Get("Content-Encoding") != "" && res.Header.Get("Content-Encoding") != "identity") {
		res.Body.Close()
		return nil, errFetch
	}
	return res, nil
}
