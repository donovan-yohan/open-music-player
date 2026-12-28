package musicbrainz

import (
	"context"
	"errors"
	"net/http"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"
)

const flightArtistPage = `{"count":1,"offset":0,"artists":[{"id":"6f12404a-c015-4b05-bc96-33594ade1227","name":"Fixture"}]}`

func TestInteractiveFlightKeepsLiveReaders(t *testing.T) {
	t.Run("artist", func(t *testing.T) {
		checkInteractiveReaders(t, flightArtistPage, (*Client).SearchInteractiveArtists)
	})
	t.Run("album", func(t *testing.T) {
		checkInteractiveReaders(t, `{"count":1,"offset":0,"release-groups":[{"id":"6f12404a-c015-4b05-bc96-33594ade1227","title":"Fixture"}]}`, (*Client).SearchInteractiveAlbums)
	})
}

func checkInteractiveReaders[T any](t *testing.T, body string, search func(*Client, context.Context, string, int, int) (*SearchResponse[T], error)) {
	withFixtureClock(t, func(t *testing.T) {
		release := make(chan struct{})
		open := sync.OnceFunc(func() { close(release) })
		defer open()
		var attempts atomic.Int32
		c := NewClientWithTransport(nil, fixtureTransport(func(req *http.Request) (*http.Response, error) {
			attempts.Add(1)
			select {
			case <-req.Context().Done():
				return nil, req.Context().Err()
			case <-release:
				return fixtureResponse(200, body), nil
			}
		}))
		type result struct {
			page *SearchResponse[T]
			err  error
		}
		start := func(ctx context.Context) <-chan result {
			ch := make(chan result, 1)
			go func() { p, e := search(c, ctx, "fixture", 8, 0); ch <- result{p, e} }()
			synctest.Wait()
			return ch
		}
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		first := start(ctx)
		if attempts.Load() != 1 {
			t.Fatal("first reader did not dispatch")
		}
		a, b := start(t.Context()), start(t.Context())
		short, stop := context.WithTimeout(t.Context(), 10*time.Millisecond)
		defer stop()
		if got := awaitDiscoverEvent(t, start(short)); !errors.Is(got.err, context.DeadlineExceeded) {
			t.Fatalf("short reader: %v", got.err)
		}
		cancel()
		if got := awaitDiscoverEvent(t, first); !errors.Is(got.err, context.Canceled) || got.page != nil {
			t.Fatalf("first reader: %+v", got)
		}
		open()
		x, y := awaitDiscoverEvent(t, a), awaitDiscoverEvent(t, b)
		if x.err != nil || y.err != nil || attempts.Load() != 1 {
			t.Fatalf("live readers: %v, %v; attempts=%d", x.err, y.err, attempts.Load())
		}
		if len(x.page.Results) != 1 || len(y.page.Results) != 1 || &x.page.Results[0] == &y.page.Results[0] {
			t.Fatal("expected independent single-row pages")
		}
	})
}

func TestInteractiveFlightLastDepartureRejectsLateBody(t *testing.T) {
	isolateFixtureBudgets(t)
	var attempts, writes atomic.Int32
	store := fixturePublicCacheWithCommand(t, func(cmd string) {
		if cmd == "set" {
			writes.Add(1)
		}
	})
	entered, release := make(chan struct{}), make(chan struct{})
	open := sync.OnceFunc(func() { close(release) })
	defer open()
	request := make(chan *http.Request, 1)
	c := NewClientWithTransport(store, fixtureTransport(func(req *http.Request) (*http.Response, error) {
		resp := fixtureResponse(200, flightArtistPage)
		if attempts.Add(1) == 1 {
			request <- req
			resp.Body = &discoverHeldBody{ReadCloser: resp.Body, entered: entered, release: release}
		}
		return resp, nil
	}))
	search := func(ctx context.Context) error { _, err := c.SearchInteractiveArtists(ctx, "held", 8, 0); return err }
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	first := make(chan error, 1)
	go func() { first <- search(ctx) }()
	awaitDiscoverEvent(t, entered)
	req := awaitDiscoverEvent(t, request)
	c.requestsMu.Lock()
	var done <-chan struct{}
	for _, flight := range c.requests {
		done = flight.done
	}
	c.requestsMu.Unlock()
	// Join at the transport boundary so a cache GET cannot signal the wait.
	lastCtx, leave := context.WithCancel(t.Context())
	defer leave()
	last := &waitObservedContext{Context: WithInteractiveCatalogRead(lastCtx), waiting: make(chan struct{})}
	second := make(chan error, 1)
	go func() { _, err := c.doRequest(last, req.URL.String()); second <- err }()
	awaitDiscoverEvent(t, last.waiting)
	cancel()
	if err := awaitDiscoverEvent(t, first); !errors.Is(err, context.Canceled) || req.Context().Err() != nil {
		t.Fatalf("first=%v provider=%v", err, req.Context().Err())
	}
	leave()
	if err := awaitDiscoverEvent(t, second); !errors.Is(err, context.Canceled) {
		t.Fatalf("last=%v", err)
	}
	awaitDiscoverEvent(t, req.Context().Done())
	if err := search(t.Context()); err != nil || attempts.Load() != 2 || writes.Load() != 1 {
		t.Fatalf("fresh request: %v attempts=%d writes=%d", err, attempts.Load(), writes.Load())
	}
	open()
	awaitDiscoverEvent(t, done)
	if err := search(t.Context()); err != nil || attempts.Load() != 2 || writes.Load() != 1 {
		t.Fatalf("warm after late body: %v attempts=%d writes=%d", err, attempts.Load(), writes.Load())
	}
}

func TestInteractiveFlightCanceledBeforeJoinOrDispatch(t *testing.T) {
	withFixtureClock(t, func(t *testing.T) {
		var calls atomic.Int32
		c := NewClientWithTransport(nil, fixtureTransport(func(req *http.Request) (*http.Response, error) {
			calls.Add(1)
			return fixtureResponse(200, flightArtistPage), nil
		}))
		ctx := WithInteractiveCatalogRead(t.Context())
		const endpoint = "https://held.fixture.invalid/a"
		if _, err := c.doRequest(ctx, endpoint); err != nil {
			t.Fatal(err)
		}
		// A distinct URL must wait for the same origin's cooldown.
		pending, leave := context.WithCancel(ctx)
		defer leave()
		result := make(chan error, 1)
		go func() { _, err := c.doRequest(pending, endpoint+"2"); result <- err }()
		synctest.Wait()
		canceled, stop := context.WithCancel(ctx)
		stop()
		if _, err := c.doRequest(canceled, endpoint+"2"); !errors.Is(err, context.Canceled) {
			t.Fatalf("already canceled: %v", err)
		}
		leave()
		if err := awaitDiscoverEvent(t, result); !errors.Is(err, context.Canceled) {
			t.Fatalf("queued: %v", err)
		}
		time.Sleep(2 * time.Second)
		synctest.Wait()
		if calls.Load() != 1 {
			t.Fatalf("abandoned request dispatched: %d", calls.Load())
		}
		if _, err := c.doRequest(ctx, endpoint+"2"); err != nil || calls.Load() != 2 {
			t.Fatalf("fresh request: %v calls=%d", err, calls.Load())
		}
	})
}

func TestInteractiveFlightFixedDeadline(t *testing.T) {
	withFixtureClock(t, func(t *testing.T) {
		var calls atomic.Int32
		c := NewClientWithTransport(nil, fixtureTransport(func(req *http.Request) (*http.Response, error) {
			calls.Add(1)
			<-req.Context().Done()
			return nil, req.Context().Err()
		}))
		start := time.Now()
		_, err := c.SearchInteractiveArtists(t.Context(), "held", 8, 0)
		if !errors.Is(err, context.DeadlineExceeded) || time.Since(start) != discoverBrowseTimeout || calls.Load() != 1 {
			t.Fatalf("err=%v duration=%s attempts=%d", err, time.Since(start), calls.Load())
		}
	})
}
