// Package radioenrichment runs the optional background importer. Radio reads
// only immutable in-memory catalogs, even during refresh and provider outages.
package radioenrichment

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"math/rand/v2"
	"net/http"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"github.com/openmusicplayer/backend/internal/logger"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
	"github.com/openmusicplayer/backend/internal/reccobeats"
)

type Worker struct {
	database  *sql.DB
	mb        *musicbrainz.Client
	transport http.RoundTripper
	pinned    *reccobeats.Catalog
	live      atomic.Pointer[reccobeats.Catalog]
	revision  int64 // only the scheduling goroutine advances this
}

func New(database *sql.DB, mb *musicbrainz.Client, pinned *reccobeats.Catalog) *Worker {
	return &Worker{database: database, mb: mb, pinned: pinned, revision: -1}
}

func (w *Worker) Lookup(id, title, artist string, ms int) (reccobeats.Profile, bool) {
	if p, ok := w.pinned.Lookup(id, title, artist, ms); ok {
		return p, true
	}
	return w.live.Load().Lookup(id, title, artist, ms)
}

// Run has one owner and no catch-up bursts. Local cache hydration precedes
// the initial randomized provider delay. The caller cancels and joins on exit.
func (w *Worker) Run(ctx context.Context) {
	w.run(ctx, time.Duration(5+rand.IntN(31))*time.Second)
}

func (w *Worker) run(ctx context.Context, delay time.Duration) {
	for ctx.Err() == nil {
		if err := w.reload(ctx); err != nil && ctx.Err() == nil {
			logger.Default().Warn(ctx, "Radio cache reload failed; retaining previous catalog", nil)
		}
		timer := time.NewTimer(delay)
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case <-timer.C:
		}
		if err := w.refresh(ctx); err != nil && ctx.Err() == nil {
			logger.Default().Warn(ctx, "Radio enrichment deferred; retaining last good profiles", nil)
		}
		delay = time.Minute + time.Duration(rand.IntN(31))*time.Second
	}
}

func (w *Worker) refresh(ctx context.Context) error {
	j, payload, err := w.resolve(ctx, w.claim)
	if j == nil {
		return err
	}
	// Settlement must survive cancellation after throttling headers arrive.
	// finish has its own deadline, and the database fences a superseded token.
	saveErr := w.finish(context.WithoutCancel(ctx), j, payload, err != nil || len(j.variants) == 0, nextDelay(err))
	return errors.Join(err, saveErr)
}

func (w *Worker) resolve(ctx context.Context, claim func(context.Context) (*job, error)) (*job, []byte, error) {
	// A pause after the reservation commits must not start a fresh budget.
	jobCtx, cancel := context.WithTimeout(ctx, 45*time.Second)
	defer cancel()
	j, err := claim(jobCtx)
	if err != nil || j == nil || len(j.variants) == 0 {
		return j, nil, err
	}
	id := j.recording.MBID
	links := make(map[string][]string)
	if j.isrcs != nil {
		links[id] = j.isrcs
	}
	if err := checkDispatch(jobCtx); err != nil {
		return j, nil, err
	}
	matched, err := collect(jobCtx, w.mb, w.transport, j.variants, links)
	j.isrcs = links[id]
	if err == nil {
		err = jobCtx.Err()
	}
	if err != nil || len(matched) != 1 {
		return j, nil, err
	}
	j.recording = matched[0].Recording
	payload, err := json.Marshal(matched[0])
	return j, payload, err
}

func nextDelay(err error) time.Duration {
	if err == nil {
		return time.Minute
	}
	var mb *musicbrainz.ISRCBackoff
	var rb *providerBackoff
	var value string
	switch {
	case errors.As(err, &mb):
		value = mb.RetryAfter
	case errors.As(err, &rb):
		value = rb.retryAfter
	default:
		return 15 * time.Minute
	}
	const longest = time.Duration(1<<63 - 1)
	value = strings.TrimSpace(value)
	if value != "" && strings.Trim(value, "0123456789") == "" {
		secs, parseErr := strconv.ParseUint(value, 10, 64)
		if parseErr != nil || secs > uint64(longest/time.Second) {
			return longest
		}
		return max(time.Hour, time.Duration(secs)*time.Second)
	}
	if date, parseErr := http.ParseTime(value); parseErr == nil {
		delay := time.Until(date)
		if delay > longest-time.Second {
			return longest
		}
		if delay > time.Hour {
			return delay.Truncate(time.Second) + time.Second
		}
	}
	return time.Hour
}
