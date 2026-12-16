package radioenrichment

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/musicbrainz"
	"github.com/openmusicplayer/backend/internal/reccobeats"
)

// Import resolves a validated operator list through the same release join
// as the scheduled single-recording job. No persistent state belongs to the CLI.
func Import(ctx context.Context, mb *musicbrainz.Client, rt http.RoundTripper, rows []reccobeats.Recording) ([]reccobeats.Entry, error) {
	return collect(ctx, mb, rt, rows, make(map[string][]string))
}

// On resume the absolute deadline may have passed before the cancellation
// timer has run. Do not rely on the transport to decline an expired request.
func checkDispatch(ctx context.Context) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if deadline, ok := ctx.Deadline(); ok && time.Until(deadline) <= 0 {
		return context.DeadlineExceeded
	}
	return nil
}

// links holds public MBID -> ISRC evidence independently of feature availability.
func collect(ctx context.Context, mb *musicbrainz.Client, rt http.RoundTripper, rows []reccobeats.Recording, links map[string][]string) ([]reccobeats.Entry, error) {
	var codes []string
	owners := make(map[string][]int)
	entries := make([]reccobeats.Entry, len(rows))
	for i, r := range rows {
		entries[i].Recording = r
		isrcs, known := links[r.MBID]
		if !known {
			if err := checkDispatch(ctx); err != nil {
				return nil, err
			}
			resolved, err := mb.PlayAlongISRCs(ctx, r.MBID)
			if err != nil {
				return nil, fmt.Errorf("MusicBrainz row %d: %w", i+1, err)
			}
			isrcs = append([]string{}, resolved...)
			links[r.MBID] = isrcs
		}
		for k, code := range isrcs {
			if !musicbrainz.ValidISRC(code) || slices.Contains(isrcs[:k], code) {
				return nil, errors.New("invalid cached ISRC")
			}
			if owners[code] == nil {
				codes = append(codes, code)
			}
			owners[code] = append(owners[code], i)
		}
		if len(codes) > 100 {
			return nil, errors.New("more than 100 ISRCs; shorten the list")
		}
	}
	provider := client{
		releaseCounts: make(map[string]int),
		http: &http.Client{
			Transport:     rt,
			Timeout:       10 * time.Second,
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		},
	}
	for batch := range slices.Chunk(codes, 10) {
		if err := provider.collect(ctx, batch, owners, entries); err != nil {
			return nil, err
		}
	}
	var matched []reccobeats.Entry
	// One local variant must cover every joined release for this MBID.
	// Otherwise a narrower duration window could hide a conflicting mix.
	for _, e := range entries {
		if len(e.Features) != provider.releaseCounts[e.MBID] {
			continue
		}
		if _, ok := e.Consensus(); ok {
			matched = append(matched, e)
			delete(provider.releaseCounts, e.MBID)
		}
	}
	return matched, nil
}

type providerBackoff struct{ retryAfter string }

func (*providerBackoff) Error() string { return "ReccoBeats throttled or unavailable" }

type client struct {
	http          *http.Client
	next          time.Time
	releaseCounts map[string]int
}

type release struct {
	ID   string `json:"id"`
	ISRC string `json:"isrc"`
}
type trackRow struct {
	release
	Title   string `json:"trackTitle"`
	Artists []struct {
		Name string `json:"name"`
	} `json:"artists"`
	DurationMS int `json:"durationMs"`
}
type featureRow struct {
	release
	reccobeats.Features
}

func (r release) valid(codes []string) bool {
	id, err := uuid.Parse(r.ID)
	return err == nil && id != uuid.Nil && id.String() == r.ID && slices.Contains(codes, r.ISRC)
}

func (c *client) collect(ctx context.Context, codes []string, owners map[string][]int, entries []reccobeats.Entry) error {
	tracks, err := fetch[trackRow](ctx, c, "track", codes)
	if err != nil {
		return fmt.Errorf("collect tracks: %w", err)
	}
	type joinedTrack struct {
		durationMS int
		variants   map[string][]int
	}
	byRelease := make(map[release]joinedTrack, len(tracks))
	matched := false
	for _, t := range tracks {
		if _, dup := byRelease[t.release]; dup || !t.valid(codes) || len(t.Artists) == 0 || len(t.Artists) > 32 {
			return errors.New("invalid or duplicate ReccoBeats track")
		}
		var artists []string
		for _, a := range t.Artists {
			if strings.TrimSpace(a.Name) == "" {
				return errors.New("invalid ReccoBeats artist")
			}
			artists = append(artists, a.Name)
		}
		metadata := reccobeats.Recording{Title: t.Title, Artist: strings.Join(artists, ", "), DurationMS: t.DurationMS}
		if !metadata.ValidMetadata() {
			return errors.New("invalid ReccoBeats metadata")
		}
		variants := make(map[string][]int)
		byRelease[t.release] = joinedTrack{t.DurationMS, variants} // retain duplicate detection even for unrelated versions
		for _, i := range owners[t.ISRC] {
			if entries[i].Matches(metadata.Title, metadata.Artist, metadata.DurationMS) {
				id := entries[i].MBID
				variants[id] = append(variants[id], i)
				matched = true
			}
		}
	}
	if !matched {
		return nil
	} // do not request features for an unmatched batch
	features, err := fetch[featureRow](ctx, c, "audio-features", codes)
	if err != nil {
		return fmt.Errorf("collect audio features: %w", err)
	}
	seen := make(map[release]bool)
	for _, f := range features {
		if !f.valid(codes) || seen[f.release] || !f.Valid() {
			return errors.New("invalid or duplicate ReccoBeats features")
		}
		seen[f.release] = true
		track := byRelease[f.release]
		for id, variants := range track.variants {
			c.releaseCounts[id]++
			if c.releaseCounts[id] > reccobeats.MaxReleases {
				return errors.New("too many ReccoBeats releases")
			}
			for _, i := range variants {
				entries[i].Features = append(entries[i].Features, f.Features)
				entries[i].ReleaseDurationsMS = append(entries[i].ReleaseDurationsMS, track.durationMS)
			}
		}
	}
	return nil
}

func fetch[T any](ctx context.Context, c *client, endpoint string, codes []string) ([]T, error) {
	if wait := time.Until(c.next); wait > 0 {
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(wait):
		}
	}
	url := "https://api.reccobeats.com/v1/" + endpoint + "?ids=" + strings.Join(codes, ",")
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, fmt.Errorf("build ReccoBeats %s request: %w", endpoint, err)
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "OpenMusicPlayer/1.0.0 (https://github.com/openmusicplayer)")
	if err := checkDispatch(ctx); err != nil {
		return nil, err
	}
	res, err := c.http.Do(req)
	c.next = time.Now().Add(time.Second)
	if err != nil {
		// net/http errors contain the full query, including recording IDs.
		if ctx.Err() != nil {
			return nil, fmt.Errorf("ReccoBeats %s: %w", endpoint, ctx.Err())
		}
		return nil, fmt.Errorf("ReccoBeats %s unavailable", endpoint)
	}
	defer res.Body.Close()
	if res.StatusCode == http.StatusTooManyRequests || res.StatusCode == http.StatusServiceUnavailable {
		return nil, &providerBackoff{res.Header.Get("Retry-After")}
	}
	if res.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("ReccoBeats %s: HTTP %d", endpoint, res.StatusCode)
	}
	const limit = 512 << 10
	data, err := io.ReadAll(io.LimitReader(res.Body, limit+1))
	if err != nil {
		return nil, fmt.Errorf("read ReccoBeats %s: %w", endpoint, err)
	}
	if len(data) > limit || !utf8.Valid(data) {
		return nil, fmt.Errorf("invalid or oversized ReccoBeats %s response", endpoint)
	}
	var payload struct {
		Content []T `json:"content"`
	}
	if err := json.Unmarshal(data, &payload); err != nil {
		return nil, fmt.Errorf("decode ReccoBeats %s: %w", endpoint, err)
	}
	if payload.Content == nil || len(payload.Content) > 256 {
		return nil, fmt.Errorf("invalid or oversized ReccoBeats %s response", endpoint)
	}
	return payload.Content, nil
}
