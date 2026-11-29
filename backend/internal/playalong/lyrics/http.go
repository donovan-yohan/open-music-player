package lyrics

import (
	"context"
	"errors"
	"io"
	"math/rand/v2"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const (
	maxResponseBytes  = 1 << 20
	maxRetryWait      = 450 * time.Millisecond
	fallbackRetryWait = 200 * time.Millisecond
)

func newHTTPClient() *http.Client {
	var protocols http.Protocols
	protocols.SetHTTP1(true) // query-bearing metadata must not enter HTTP/2 frame diagnostics
	return &http.Client{
		Transport: &http.Transport{
			Protocols:              &protocols,
			DialContext:            (&net.Dialer{Timeout: time.Second, KeepAlive: 30 * time.Second}).DialContext,
			TLSHandshakeTimeout:    time.Second,
			ResponseHeaderTimeout:  1500 * time.Millisecond,
			MaxResponseHeaderBytes: 16 << 10,
			MaxIdleConns:           4,
			MaxIdleConnsPerHost:    2,
			MaxConnsPerHost:        4,
			IdleConnTimeout:        30 * time.Second,
		},
		Timeout:       2 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
}

// Backoff is provider-scoped and contains no track data. An excessive
// Retry-After stops retries rather than being clipped to an earlier retry.
// Cache and overlap/work admission policy remain with the caller.
type providerBackoff struct {
	mu    sync.Mutex
	until time.Time
}

func (b *providerBackoff) wait(ctx context.Context) bool {
	for {
		b.mu.Lock()
		delay := time.Until(b.until)
		b.mu.Unlock()
		if delay <= 0 {
			return ctx.Err() == nil
		}
		if delay > maxRetryWait {
			return false
		}
		if deadline, ok := ctx.Deadline(); ok && time.Until(deadline) <= delay {
			return false
		}
		timer := time.NewTimer(delay)
		select {
		case <-ctx.Done():
			timer.Stop()
			return false
		case <-timer.C:
		}
	}
}

func (b *providerBackoff) note(value string) {
	now := time.Now()
	until := now.Add(fallbackRetryWait)
	// ParseUint can report range before reaching a trailing non-digit.
	// Only a wholly decimal overflow is an excessive delay, not a bad header.
	if secs, err := strconv.ParseUint(value, 10, 63); err == nil || (errors.Is(err, strconv.ErrRange) && strings.Trim(value, "0123456789") == "") {
		const durationMax = time.Duration(1<<63 - 1)
		if err != nil || secs > uint64(durationMax/time.Second) {
			until = now.Add(durationMax)
		} else {
			until = now.Add(time.Duration(secs) * time.Second)
		}
	} else if date, err := http.ParseTime(value); err == nil && date.After(now) {
		until = date
	}
	if delay := until.Sub(now); delay < fallbackRetryWait {
		until = now.Add(fallbackRetryWait)
	}
	until = until.Add(time.Duration(rand.IntN(50)) * time.Millisecond)
	b.mu.Lock()
	if until.After(b.until) {
		b.until = until
	}
	b.mu.Unlock()
}

func (r *Resolver) get(ctx context.Context, uri string, query url.Values, limit *providerBackoff) ([]byte, error) {
	for range 2 { // at most one retry, only on a short 429
		if !limit.wait(ctx) {
			return nil, ErrUnavailable
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, uri+"?"+query.Encode(), nil)
		if err != nil {
			return nil, ErrUnavailable
		}
		req.Header.Set("User-Agent", r.userAgent)
		req.Header.Set("Accept", "application/json")
		res, err := r.http.Do(req)
		if err != nil {
			return nil, ErrUnavailable
		} // never echo URLs/transport errors
		if res.StatusCode == http.StatusTooManyRequests {
			limit.note(strings.TrimSpace(res.Header.Get("Retry-After")))
			_ = res.Body.Close()
			continue
		}
		return readBody(res)
	}
	return nil, ErrUnavailable
}

func readBody(res *http.Response) ([]byte, error) {
	defer res.Body.Close()
	switch res.StatusCode {
	case http.StatusNotFound:
		return nil, ErrNotFound
	case http.StatusOK:
	default:
		return nil, ErrUnavailable
	}
	if res.ContentLength > maxResponseBytes {
		return nil, ErrUnavailable
	}
	raw, err := io.ReadAll(io.LimitReader(res.Body, maxResponseBytes+1))
	if err != nil || len(raw) > maxResponseBytes || !utf8.Valid(raw) {
		return nil, ErrUnavailable
	}
	return raw, nil
}
