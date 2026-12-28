package musicbrainz

import (
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"
)

// One process-local budget per provider origin/application, including Clients
// constructed separately. The production client has one fixed provider origin.
// This does not coordinate other processes or applications sharing an IP.
var providerBudgets = struct {
	sync.Mutex
	origins map[string]*requestBudget
}{origins: make(map[string]*requestBudget)}

type requestBudget struct {
	slot chan struct{}
	next time.Time // protected by slot, never reserved by canceled waiters
}

// Wrap a copy, retaining the configured timeout, redirect policy, cookie jar
// and underlying transport without mutating a Client used by other goroutines.
// Admission is per RoundTrip so automatic canonical-ID redirects are paced too.
func (c *Client) doPacedRequest(req *http.Request) (*http.Response, error) {
	client := *c.httpClient
	if recordingSourceRead(req.Context()) || interactiveCatalogRead(req.Context()) {
		// Exact recording and interactive catalog reads never follow a second
		// URL, even when the redirect points to another path on this provider.
		client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	}
	return doPacedRequestWithClient(req, client, sharedBackoff)
}

type backoffOwner int

const (
	sharedBackoff backoffOwner = iota
	reportedISRCBackoff
)

func doPacedRequestWithClient(req *http.Request, client http.Client, owner backoffOwner) (*http.Response, error) {
	transport := client.Transport
	if transport == nil {
		transport = http.DefaultTransport
	}
	client.Transport = pacedTransport{next: transport, owner: owner}
	return client.Do(req)
}

type pacedTransport struct {
	next  http.RoundTripper
	owner backoffOwner
}

// The normal one-second gap still applies to absent, zero and past values.
func retryAfter(resp *http.Response, now time.Time) time.Time {
	value := strings.TrimSpace(resp.Header.Get("Retry-After"))
	if value != "" && strings.Trim(value, "0123456789") == "" {
		const longest = time.Duration(1<<63 - 1)
		seconds, err := strconv.ParseUint(value, 10, 64)
		if err != nil || seconds > uint64(longest/time.Second) {
			return now.Add(longest)
		}
		return now.Add(time.Duration(seconds) * time.Second)
	}
	date, _ := http.ParseTime(value)
	return date
}

func (p pacedTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	ctx := req.Context()
	scheme, host := strings.ToLower(req.URL.Scheme), strings.ToLower(req.URL.Host)
	if scheme == "https" {
		host = strings.TrimSuffix(host, ":443")
	}
	if scheme == "http" {
		host = strings.TrimSuffix(host, ":80")
	}
	key := scheme + "://" + host + " " + userAgent
	providerBudgets.Lock()
	budget := providerBudgets.origins[key]
	if budget == nil {
		budget = &requestBudget{slot: make(chan struct{}, 1)}
		providerBudgets.origins[key] = budget
	}
	providerBudgets.Unlock()

	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case budget.slot <- struct{}{}:
	}
	defer func() { <-budget.slot }()
	if delay := time.Until(budget.next); delay > 0 {
		// Don't tie up the shared slot through a provider outage. A later read
		// can try again when the hold ends; cache hits never enter this path.
		if delay > time.Second {
			if err := ctx.Err(); err != nil {
				return nil, err
			}
			return nil, ErrCatalogBusy
		}
		timer := time.NewTimer(delay)
		defer timer.Stop()
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-timer.C:
		}
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}

	// Keep admission owned through header return to prevent dispatch overtaking.
	// A conservative one-second cooldown after headers guarantees start spacing
	// even if this goroutine is delayed immediately before HTTP dispatch. Body
	// reads and JSON conversion do not hold the slot. No background timer owner.
	resp, err := weeklyRoundTrip(req, p.next)
	now := time.Now()
	budget.next = now.Add(time.Second)
	if resp != nil && (resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode == http.StatusServiceUnavailable) {
		// The ISRC worker durably schedules its own next attempt. An explicit
		// global hold applies to all traffic, regardless of who received it.
		if p.owner == sharedBackoff || resp.Header.Get("X-RateLimit-Zone") == "global" {
			if until := retryAfter(resp, now); until.After(budget.next) {
				budget.next = until
			}
		}
	}
	return resp, err
}
