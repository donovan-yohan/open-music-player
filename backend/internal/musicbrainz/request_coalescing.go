package musicbrainz

import (
	"context"
	"errors"
	"fmt"
)

type inflightRequest struct {
	callers       int // interactive readers, protected by requestsMu
	cancel        context.CancelFunc
	done          chan struct{}
	body          []byte // read-only bytes; each caller independently decodes its own DTO
	err           error
	ownerCanceled bool
	next          *inflightRequest // protected by requestsMu; shared bounded takeover
}

// Share only overlapping identical public provider reads on this Client. This
// is not another persistent cache or cross-process stampede protection. A cache
// hit never reaches this method; skipCache still skips cache but may share I/O.
func (c *Client) doRequest(ctx context.Context, reqURL string) ([]byte, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	// Different response/retry ceilings must never inherit an unbounded flight
	// (or impose a bounded leader failure on ordinary metadata consumers).
	flightKey := reqURL
	bounded := radarReadBounded(ctx)
	if bounded {
		flightKey += "\x00radar-1mib-1retry"
	}
	source := recordingSourceRead(ctx)
	if source {
		flightKey += "\x00recording-source"
	}
	interactive := interactiveCatalogRead(ctx)
	if interactive {
		flightKey += "\x00interactive-catalog"
	}
	budget := weeklyBudget(ctx)
	if budget != nil {
		flightKey += fmt.Sprintf("\x00weekly-4requests-2mib-%p", budget)
	}
	// Only public interactive reads can run independently of the first
	// caller. Never detach a caller-specific budget or another read policy.
	sharedInteractive := interactive && !bounded && !source && budget == nil
	c.requestsMu.Lock()
	if err := ctx.Err(); err != nil {
		c.requestsMu.Unlock()
		return nil, err
	}
	pending := c.requests[flightKey]
	leader := pending == nil
	if leader {
		pending = &inflightRequest{done: make(chan struct{})}
		if c.requests == nil {
			c.requests = make(map[string]*inflightRequest)
		}
		c.requests[flightKey] = pending
		if sharedInteractive {
			fillCtx, cancel := context.WithTimeout(WithInteractiveCatalogRead(context.Background()), discoverBrowseTimeout)
			pending.cancel = cancel
			go c.runInteractiveRequest(fillCtx, flightKey, reqURL, pending)
		}
	}
	if sharedInteractive {
		// Even the first reader waits independently of the transport.
		leader = false
		pending.callers++
		defer c.leaveInteractiveRequest(flightKey, pending)
	}
	c.requestsMu.Unlock()

	for {
		if leader {
			// A synchronous owner keeps its original context, pacing, response and
			// retry limits. No detached worker or renewed deadline is introduced.
			pending.body, pending.err = c.requestWithRetry(ctx, reqURL)
			pending.ownerCanceled = ctx.Err() != nil && errors.Is(pending.err, ctx.Err())
			c.requestsMu.Lock()
			delete(c.requests, flightKey)
			close(pending.done)
			c.requestsMu.Unlock()
			return pending.body, pending.err
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-pending.done:
			if err := ctx.Err(); err != nil {
				return nil, err
			}
			// Ordinary metadata still shares leader failures. Only a live radar
			// waiter may recover actual owner cancellation, not provider errors.
			if !bounded || !pending.ownerCanceled {
				return pending.body, pending.err
			}
		}
		c.requestsMu.Lock()
		if pending.next == nil {
			pending.next = c.requests[flightKey]
			if pending.next == nil {
				pending.next = &inflightRequest{done: make(chan struct{})}
				c.requests[flightKey] = pending.next
				leader = true
			}
		}
		// Retain the successor on the retired flight so even a delayed original
		// waiter joins that same takeover rather than launching duplicate I/O.
		pending = pending.next
		c.requestsMu.Unlock()
	}
}

func (c *Client) runInteractiveRequest(ctx context.Context, key, reqURL string, flight *inflightRequest) {
	defer flight.cancel()
	flight.body, flight.err = c.requestWithRetry(ctx, reqURL)
	if err := ctx.Err(); err != nil {
		flight.body, flight.err = nil, err
	}
	c.requestsMu.Lock()
	if c.requests[key] == flight {
		delete(c.requests, key)
	}
	close(flight.done)
	c.requestsMu.Unlock()
}

func (c *Client) leaveInteractiveRequest(key string, flight *inflightRequest) {
	c.requestsMu.Lock()
	defer c.requestsMu.Unlock()
	flight.callers--
	if flight.callers == 0 && c.requests[key] == flight {
		// A later reader must not join the abandoned transport while it unwinds.
		delete(c.requests, key)
		flight.cancel()
	}
}
