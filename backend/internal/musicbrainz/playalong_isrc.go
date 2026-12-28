package musicbrainz

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"regexp"
	"time"
)

const (
	playAlongISRCTimeout  = 2500 * time.Millisecond
	playAlongISRCMaxBytes = 32 << 10
	playAlongISRCMaxItems = 32
)

var (
	playAlongISRC               = regexp.MustCompile(`^[A-Z]{2}[A-Z0-9]{3}[0-9]{7}$`)
	errPlayAlongISRCUnavailable = errors.New("MusicBrainz recording ISRC lookup unavailable")
	errPlayAlongRecordingID     = errors.New("invalid MusicBrainz recording ID")
)

// ValidISRC applies the same wire rules to cached recording links.
func ValidISRC(code string) bool { return playAlongISRC.MatchString(code) }

// ISRCBackoff lets background callers defer their next job without exposing
// request URLs or provider response bodies in diagnostics.
type ISRCBackoff struct{ RetryAfter string }

func (*ISRCBackoff) Error() string { return errPlayAlongISRCUnavailable.Error() }
func (*ISRCBackoff) Unwrap() error { return errPlayAlongISRCUnavailable }

// PlayAlongISRCs obtains the ISRCs of one canonical recording ID. It uses the
// ordinary shared MusicBrainz pacer, but performs a single exact request with
// no redirects, lookup cache, or URL-bearing diagnostics. A missing recording
// or one with no assigned ISRCs is not an error.
func (c *Client) PlayAlongISRCs(ctx context.Context, recordingID string) ([]string, error) {
	if !validDiscoverID(recordingID) {
		return nil, errPlayAlongRecordingID
	}
	ctx, cancel := context.WithTimeout(ctx, playAlongISRCTimeout)
	defer cancel()
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, baseURL+"/recording/"+recordingID+"?fmt=json&inc=isrcs", nil)
	if err != nil {
		return nil, errPlayAlongISRCUnavailable
	}
	req.Header.Set("User-Agent", userAgent)
	req.Header.Set("Accept", "application/json")
	client := *c.httpClient
	client.Jar = nil
	client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	res, err := doPacedRequestWithClient(req, client, reportedISRCBackoff)
	if err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, errPlayAlongISRCUnavailable
	}
	defer res.Body.Close()
	// Background workers must honor throttling even if canceled as headers arrive.
	if res.StatusCode == http.StatusTooManyRequests || res.StatusCode == http.StatusServiceUnavailable {
		return nil, &ISRCBackoff{RetryAfter: res.Header.Get("Retry-After")}
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if res.StatusCode == http.StatusNotFound {
		return nil, nil
	}
	if res.StatusCode != http.StatusOK || res.ContentLength > playAlongISRCMaxBytes {
		return nil, errPlayAlongISRCUnavailable
	}
	raw, err := io.ReadAll(io.LimitReader(res.Body, playAlongISRCMaxBytes+1))
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if err != nil || len(raw) > playAlongISRCMaxBytes {
		return nil, errPlayAlongISRCUnavailable
	}
	var data struct {
		ID    string   `json:"id"`
		ISRCs []string `json:"isrcs"`
	}
	// MusicBrainz's recording serializer emits an array (possibly empty)
	// when inc=isrcs is requested. An absent or null field is not evidence.
	if json.Unmarshal(raw, &data) != nil || data.ID != recordingID || data.ISRCs == nil || len(data.ISRCs) > playAlongISRCMaxItems {
		return nil, errPlayAlongISRCUnavailable
	}
	var out []string
	seen := make(map[string]bool, len(data.ISRCs))
	for _, isrc := range data.ISRCs {
		if !ValidISRC(isrc) {
			return nil, errPlayAlongISRCUnavailable
		}
		if !seen[isrc] {
			seen[isrc] = true
			out = append(out, isrc)
		}
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	return out, nil
}
