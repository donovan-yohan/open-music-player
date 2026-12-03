package analyzer

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"
)

const (
	ChordAnalyzerName         = "chordino"
	MaxChordDurationMS        = 15 * 60 * 1000
	MaxChordSourceBytes int64 = 256 << 20
	// Keep the normalized public document within the API's 256 KiB JSONB bound.
	MaxChordSegments = 3500
	// Chords use the decoded duration, allowing up to one second of container
	// or persisted-duration rounding. The requested duration is never used to scale cues.
	ChordDurationToleranceMS = 1000
	maxChordResponseBytes    = 1 << 20
)

var (
	ErrChordsUnavailable   = errors.New("chord analysis unavailable")
	ErrChordSourceMismatch = errors.New("chord analysis source mismatch")
	chordSHA256            = regexp.MustCompile(`^sha256:[0-9a-f]{64}$`)
	chordVersion           = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}$`)
	// Built-in Chordino compact notation (including named slash bass).
	chordSymbol = regexp.MustCompile(`^(N|[A-G][#b]?(m7b5|maj7|m[67]?|[67]|dim|aug)?(/[A-G][#b]?)?)$`)
)

// ChordRequest selects only the committed object. An empty digest or zero byte
// count is unknown; a supplied value must match the complete object bytes.
type ChordRequest struct {
	StorageKey   string `json:"storage_key"`
	DurationMS   int    `json:"duration_ms"`
	SourceSHA256 string `json:"source_sha256,omitempty"`
	SourceBytes  int64  `json:"source_bytes,omitempty"`
}

type ChordChart struct {
	Analyzer        string         `json:"analyzer"`
	AnalyzerVersion string         `json:"analyzer_version"`
	DurationMS      int            `json:"duration_ms"`
	Segments        []ChordSegment `json:"segments"`
	SourceSHA256    string         `json:"source_sha256"`
}

// PublicJSON is the persistence/public projection of an already validated
// worker chart. Keep the digest on the internal wire only.
func (c ChordChart) PublicJSON() (json.RawMessage, error) {
	return json.Marshal(struct {
		Analyzer string         `json:"analyzer"`
		Version  string         `json:"analyzer_version"`
		Duration int            `json:"duration_ms"`
		Segments []ChordSegment `json:"segments"`
	}{c.Analyzer, c.AnalyzerVersion, c.DurationMS, c.Segments})
}

// ChordSegment is a half-open interval on the decoded source timeline. "N"
// means explicit no-chord; gaps are also allowed.
type ChordSegment struct {
	StartMS int    `json:"start_ms"`
	EndMS   int    `json:"end_ms"`
	Symbol  string `json:"symbol"`
}

func (r ChordRequest) Validate() error {
	key := r.StorageKey
	if len(key) == 0 || len(key) > 500 || !utf8.ValidString(key) || strings.TrimSpace(key) != key ||
		strings.ContainsAny(key, ":\\") || strings.ContainsFunc(key, unicode.IsControl) {
		return errors.New("invalid storage_key")
	}
	for part := range strings.SplitSeq(key, "/") {
		if part == "" || part == "." || part == ".." {
			return errors.New("invalid storage_key")
		}
	}
	if r.DurationMS <= 0 || r.DurationMS > MaxChordDurationMS {
		return errors.New("duration_ms outside supported range")
	}
	if r.SourceSHA256 != "" && !chordSHA256.MatchString(r.SourceSHA256) {
		return errors.New("invalid source_sha256")
	}
	if r.SourceBytes < 0 || r.SourceBytes > MaxChordSourceBytes {
		return errors.New("source_bytes outside supported range")
	}
	return nil
}

func ValidChordAnalyzerVersion(version string) bool { return chordVersion.MatchString(version) }
func ValidChordSymbol(symbol string) bool           { return chordSymbol.MatchString(symbol) }

func ChordDurationMatches(declaredMS, decodedMS int) bool {
	if declaredMS <= 0 || declaredMS > MaxChordDurationMS || decodedMS <= 0 || decodedMS > MaxChordDurationMS {
		return false
	}
	diff := declaredMS - decodedMS
	return diff >= -ChordDurationToleranceMS && diff <= ChordDurationToleranceMS
}

// ValidateFor checks the normalized response against the captured request.
func (c ChordChart) ValidateFor(r ChordRequest) error {
	if c.Analyzer != ChordAnalyzerName || !ValidChordAnalyzerVersion(c.AnalyzerVersion) {
		return errors.New("invalid chord analyzer identity")
	}
	if !chordSHA256.MatchString(c.SourceSHA256) || (r.SourceSHA256 != "" && c.SourceSHA256 != r.SourceSHA256) ||
		!ChordDurationMatches(r.DurationMS, c.DurationMS) {
		return ErrChordSourceMismatch
	}
	if len(c.Segments) == 0 || len(c.Segments) > MaxChordSegments {
		return errors.New("invalid chord segment count")
	}
	end := 0
	for _, s := range c.Segments {
		if s.StartMS < end || s.EndMS <= s.StartMS || s.EndMS > c.DurationMS || !ValidChordSymbol(s.Symbol) {
			return errors.New("invalid chord segment")
		}
		end = s.EndMS
	}
	return nil
}

// AnalyzeChords calls the internal, optional /chords worker without redirects,
// forward proxies or shared cookies. Ordinary analysis retains its own transport.
func (c *ServiceClient) AnalyzeChords(ctx context.Context, req ChordRequest) (ChordChart, error) {
	if c == nil || c.client == nil || c.endpoint == "" || c.authToken == "" {
		return ChordChart{}, ErrChordsUnavailable
	}
	if err := req.Validate(); err != nil {
		return ChordChart{}, err
	}
	body, err := json.Marshal(req)
	if err != nil {
		return ChordChart{}, fmt.Errorf("encode chord request: %w", err)
	}
	endpoint := strings.TrimSuffix(c.endpoint, "/analyze") + "/chords"
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
	if err != nil {
		return ChordChart{}, fmt.Errorf("build chord request: %w", err)
	}
	httpReq.Header.Set("Content-Type", "application/json")
	httpReq.Header.Set("Accept", "application/json")
	httpReq.Header.Set("Authorization", "Bearer "+c.authToken)
	client := *c.client
	transport := client.Transport
	if transport == nil {
		transport = http.DefaultTransport
	}
	base, ok := transport.(*http.Transport)
	if !ok || base == nil {
		return ChordChart{}, errors.New("chord analyzer requires a direct HTTP transport")
	}
	direct := base.Clone()
	direct.Proxy = nil
	defer direct.CloseIdleConnections()
	client.Transport = direct
	client.Jar = nil
	client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	resp, err := client.Do(httpReq)
	if err != nil {
		return ChordChart{}, fmt.Errorf("call chord analyzer: %w", err)
	}
	defer resp.Body.Close()
	switch resp.StatusCode {
	case http.StatusOK:
	case http.StatusServiceUnavailable, http.StatusNotFound:
		return ChordChart{}, ErrChordsUnavailable
	case http.StatusConflict:
		return ChordChart{}, ErrChordSourceMismatch
	case http.StatusRequestEntityTooLarge, http.StatusUnsupportedMediaType, http.StatusUnprocessableEntity:
		return ChordChart{}, fmt.Errorf("%w: chord analyzer returned HTTP %d", ErrUnsupported, resp.StatusCode)
	default:
		return ChordChart{}, fmt.Errorf("chord analyzer returned HTTP %d", resp.StatusCode)
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxChordResponseBytes+1))
	if err != nil {
		return ChordChart{}, fmt.Errorf("read chord response: %w", err)
	}
	if len(raw) > maxChordResponseBytes {
		return ChordChart{}, errors.New("chord response exceeds byte limit")
	}
	return decodeChordChart(raw, req)
}

func decodeChordChart(raw []byte, req ChordRequest) (ChordChart, error) {
	var wire struct {
		Analyzer        string `json:"analyzer"`
		AnalyzerVersion string `json:"analyzer_version"`
		DurationMS      int    `json:"duration_ms"`
		Segments        []struct {
			StartMS *int   `json:"start_ms"`
			EndMS   int    `json:"end_ms"`
			Symbol  string `json:"symbol"`
		} `json:"segments"`
		SourceSHA256 string `json:"source_sha256"`
	}
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&wire) != nil || decoder.Decode(new(json.RawMessage)) != io.EOF || len(wire.Segments) > MaxChordSegments {
		return ChordChart{}, errors.New("invalid chord response JSON")
	}
	chart := ChordChart{
		Analyzer: wire.Analyzer, AnalyzerVersion: wire.AnalyzerVersion, DurationMS: wire.DurationMS,
		Segments: make([]ChordSegment, 0, len(wire.Segments)), SourceSHA256: wire.SourceSHA256,
	}
	for _, s := range wire.Segments {
		if s.StartMS == nil {
			return ChordChart{}, errors.New("missing chord segment start_ms")
		}
		chart.Segments = append(chart.Segments, ChordSegment{StartMS: *s.StartMS, EndMS: s.EndMS, Symbol: s.Symbol})
	}
	if err := chart.ValidateFor(req); err != nil {
		return ChordChart{}, err
	}
	return chart, nil
}
