package listenbrainz

import (
	"cmp"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"slices"
	"time"

	"github.com/openmusicplayer/backend/internal/catalog"
)

// RecordingNeighbors is for an explicit operator-selected public MBID. Neither
// a search nor a radio session makes a network request for a listener's seed.
func (c *Client) RecordingNeighbors(ctx context.Context, seed string) (catalog.RecordingNeighbors, error) {
	var empty catalog.RecordingNeighbors
	if !catalog.ValidID(seed) {
		return empty, ErrBadPayload
	}
	q := url.Values{"algorithm": {catalog.RecordingAlgorithm}, "recording_mbids": {seed}}
	ctx, cancel := context.WithTimeout(ctx, defaultTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.baseURL+"/similar-recordings/json?"+q.Encode(), nil)
	if err != nil {
		return empty, ErrUnreachable
	}
	req.Header.Set("User-Agent", "SoundQ/1.0 (catalog-admin; public recording metadata)")
	client := *c.httpClient
	client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	started := time.Now().UTC()
	res, err := client.Do(req)
	if err != nil {
		return empty, ErrUnreachable
	}
	defer res.Body.Close()
	switch res.StatusCode {
	case http.StatusTooManyRequests:
		return empty, ErrRateLimited
	case http.StatusOK:
	default:
		return empty, ErrUpstreamStatus
	}
	raw, err := io.ReadAll(io.LimitReader(res.Body, maxResponseBytes+1))
	if err != nil {
		return empty, ErrUnreachable
	}
	links, err := parseRecordingNeighbors(seed, raw)
	if err != nil {
		return empty, err
	}
	return catalog.RecordingNeighbors{MBID: seed, RetrievedAt: started, Related: links}, nil
}

func parseRecordingNeighbors(seed string, raw []byte) ([]string, error) {
	var rows []struct {
		ID        string `json:"recording_mbid"`
		Reference string `json:"reference_mbid"`
		Algorithm string `json:"algorithm"`
		Score     int    `json:"score"`
	}
	if len(raw) > maxResponseBytes || json.Unmarshal(raw, &rows) != nil || rows == nil || len(rows) > 100 {
		return nil, ErrBadPayload
	}
	weights := make(map[string]int, len(rows))
	ids := make([]string, 0, len(rows))
	for _, row := range rows {
		if row.Reference != seed || row.ID == seed || !catalog.ValidID(row.ID) || row.Score < 1 || (row.Algorithm != "" && row.Algorithm != catalog.RecordingAlgorithm) {
			return nil, ErrBadPayload
		}
		if weights[row.ID] == 0 {
			ids = append(ids, row.ID)
		}
		weights[row.ID] = max(weights[row.ID], row.Score)
	}
	slices.SortFunc(ids, func(a, b string) int { return cmp.Or(cmp.Compare(weights[b], weights[a]), cmp.Compare(a, b)) })
	return ids, nil
}
