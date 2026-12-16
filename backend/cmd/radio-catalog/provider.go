package main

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

	"github.com/openmusicplayer/backend/internal/reccobeats"
)

type client struct {
	http *http.Client
	next time.Time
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
	byRelease := make(map[release]reccobeats.Recording, len(tracks))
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
		byRelease[t.release] = metadata
	}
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
		t, ok := byRelease[f.release]
		if !ok {
			continue
		}
		for _, i := range owners[f.ISRC] {
			e := &entries[i]
			if e.Matches(t.Title, t.Artist, t.DurationMS) {
				if len(e.Features) >= reccobeats.MaxReleases {
					return errors.New("too many ReccoBeats releases")
				}
				e.Features = append(e.Features, f.Features)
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
