// Package reccobeats reads operator-built radio snapshots. No network or
// database client belongs on the listening path.
package reccobeats

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"iter"
	"os"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/google/uuid"
	"golang.org/x/text/cases"
	"golang.org/x/text/unicode/norm"
)

type Profile struct {
	BPM, Energy, Valence, Danceability, Acousticness, Instrumentalness float64
	Mode                                                               string
}

type Recording struct {
	MBID       string `json:"mbid"`
	Title      string `json:"title"`
	Artist     string `json:"artist"`
	DurationMS int    `json:"durationMs"`
}

// Features retains explicit zeroes separately from missing observations.
type Features struct {
	Tempo            *float64 `json:"tempo"`
	Energy           *float64 `json:"energy"`
	Valence          *float64 `json:"valence"`
	Danceability     *float64 `json:"danceability"`
	Acousticness     *float64 `json:"acousticness"`
	Instrumentalness *float64 `json:"instrumentalness"`
	Mode             *int     `json:"mode"`
}

type Entry struct {
	Recording
	Features           []Features `json:"features"`
	ReleaseDurationsMS []int      `json:"releaseDurationsMs,omitempty"`
}

type Catalog struct{ byID map[string]match }
type match struct {
	Recording
	profile      Profile
	minMS, maxMS int
}

const (
	maxRows             = 50
	MaxReleases         = 64
	durationToleranceMS = 2000
)

// As in playalong/lyrics, retain punctuation, script and version markers.
func identity(s string) string {
	if len(s) > 512 || !utf8.ValidString(s) || strings.IndexFunc(s, unicode.IsControl) >= 0 {
		return ""
	}
	return strings.Join(strings.Fields(cases.Fold().String(norm.NFKC.String(s))), " ")
}

func validDuration(ms int) bool { return ms >= 1000 && ms <= 24*60*60*1000 }

func (r Recording) ValidMetadata() bool {
	return validDuration(r.DurationMS) && identity(r.Title) != "" && identity(r.Artist) != ""
}

func (r Recording) sameCredits(title, artist string) bool {
	return identity(title) == identity(r.Title) && identity(artist) == identity(r.Artist)
}

func (r Recording) Matches(title, artist string, ms int) bool {
	return validDuration(ms) && ms >= r.DurationMS-durationToleranceMS && ms <= r.DurationMS+durationToleranceMS && r.sameCredits(title, artist)
}

// Intersect the provider windows. Centering a second tolerance on a matched
// local copy would make the result depend on which copy was indexed first.
func (e Entry) durationWindow() (int, int, bool) {
	durations := e.ReleaseDurationsMS
	if durations == nil {
		// Older operator snapshots only carry the approved list duration.
		durations = []int{e.DurationMS}
	} else if len(durations) != len(e.Features) || len(durations) == 0 {
		return 0, 0, false
	}
	for _, ms := range durations {
		if !validDuration(ms) {
			return 0, 0, false
		}
	}
	lo := slices.Max(durations) - durationToleranceMS
	hi := slices.Min(durations) + durationToleranceMS
	return lo, hi, lo <= e.DurationMS && e.DurationMS <= hi
}

// Lookup never consults the filesystem or an external service. A nil catalog is a miss.
func (c *Catalog) Lookup(recordingID, title, artist string, durationMs int) (Profile, bool) {
	if c != nil && len(recordingID) == 36 {
		if m, ok := c.byID[recordingID]; ok && validDuration(durationMs) &&
			durationMs >= m.minMS && durationMs <= m.maxMS && m.sameCredits(title, artist) {
			return m.profile, true
		}
	}
	return Profile{}, false
}

func readRows[T any](path string, limit int64, recording func(T) Recording) ([]T, error) {
	info, err := os.Stat(path)
	if err != nil {
		return nil, fmt.Errorf("stat catalog file: %w", err)
	}
	if !info.Mode().IsRegular() || info.Size() > limit {
		return nil, errors.New("expected bounded regular JSON file")
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, fmt.Errorf("open catalog file: %w", err)
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, limit+1))
	if err != nil {
		return nil, fmt.Errorf("read catalog file: %w", err)
	}
	if int64(len(data)) > limit || !utf8.Valid(data) {
		return nil, errors.New("invalid JSON file size or encoding")
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	token, err := dec.Token()
	if err != nil || token != json.Delim('[') {
		return nil, errors.New("expected JSON array")
	}
	var rows []T
	seen := map[string]bool{}
	for dec.More() {
		if len(rows) >= maxRows {
			return nil, fmt.Errorf("maximum %d recordings", maxRows)
		}
		var row T
		if err := dec.Decode(&row); err != nil {
			return nil, fmt.Errorf("invalid JSON row %d: %w", len(rows)+1, err)
		}
		r := recording(row)
		id, err := uuid.Parse(r.MBID)
		if err != nil || id == uuid.Nil || id.String() != r.MBID || seen[r.MBID] || !r.ValidMetadata() {
			return nil, fmt.Errorf("invalid or duplicate recording at row %d", len(rows)+1)
		}
		seen[r.MBID] = true
		rows = append(rows, row)
	}
	if end, err := dec.Token(); err != nil || end != json.Delim(']') || dec.Decode(new(any)) != io.EOF || len(rows) == 0 {
		return nil, errors.New("expected one nonempty JSON array")
	}
	return rows, nil
}

func ReadList(path string) ([]Recording, error) {
	return readRows(path, 64<<10, func(r Recording) Recording { return r })
}

func Load(path string) (*Catalog, error) {
	rows, err := readRows(path, 1<<20, func(e Entry) Recording { return e.Recording })
	if err != nil {
		return nil, fmt.Errorf("load radio snapshot: %w", err)
	}
	return NewCatalog(slices.Values(rows))
}

// RecordingIDs lists the operator-pinned IDs that background imports must skip.
func (c *Catalog) RecordingIDs() []string {
	ids := []string{}
	if c != nil {
		for id := range c.byID {
			ids = append(ids, id)
		}
	}
	return ids
}

// NewCatalog builds a read-only index. A database refresh has its own row cap,
// but must pass the same validation as an operator snapshot.
func NewCatalog(rows iter.Seq[Entry]) (*Catalog, error) {
	c := &Catalog{byID: make(map[string]match)}
	for e := range rows {
		p, ok := e.Consensus()
		id, err := uuid.Parse(e.MBID)
		_, duplicate := c.byID[e.MBID]
		if !ok || err != nil || id == uuid.Nil || id.String() != e.MBID || duplicate || !e.ValidMetadata() {
			return nil, fmt.Errorf("invalid or conflicting recording at row %d", len(c.byID)+1)
		}
		lo, hi, valid := e.durationWindow()
		if !valid {
			return nil, fmt.Errorf("invalid release durations at row %d", len(c.byID)+1)
		}
		c.byID[e.MBID] = match{Recording: e.Recording, profile: p, minMS: lo, maxMS: hi}
	}
	return c, nil
}

func (f Features) Valid() bool {
	if f.Tempo == nil || *f.Tempo < 20 || *f.Tempo > 300 {
		return false
	}
	for _, v := range []*float64{f.Energy, f.Valence, f.Danceability, f.Acousticness, f.Instrumentalness} {
		if v == nil || *v < 0 || *v > 1 {
			return false
		}
	}
	return f.Mode == nil || *f.Mode == -1 || *f.Mode == 0 || *f.Mode == 1
}

func (f Features) mode() string {
	if f.Mode != nil {
		switch *f.Mode {
		case 0:
			return "minor"
		case 1:
			return "major"
		}
	}
	return ""
}

// Consensus admits small release-to-release rounding differences, not a
// half-time alternative or a different mix. Midranges give repeated releases
// no extra weight. Disagreement on mode removes only that hint.
func (e Entry) Consensus() (Profile, bool) {
	if len(e.Features) == 0 || len(e.Features) > MaxReleases {
		return Profile{}, false
	}
	var lo, hi [6]float64
	mode := e.Features[0].mode()
	for i, f := range e.Features {
		if !f.Valid() {
			return Profile{}, false
		}
		if mode != f.mode() {
			mode = ""
		}
		values := [6]float64{*f.Tempo, *f.Energy, *f.Valence, *f.Danceability, *f.Acousticness, *f.Instrumentalness}
		if i == 0 {
			lo, hi = values, values
		}
		for j, v := range values {
			lo[j] = min(lo[j], v)
			hi[j] = max(hi[j], v)
		}
	}
	var mid [6]float64
	for j, span := range [...]float64{1, .05, .05, .05, .05, .05} {
		if hi[j] > lo[j]+span {
			return Profile{}, false
		}
		mid[j] = (lo[j] + hi[j]) / 2
	}
	return Profile{mid[0], mid[1], mid[2], mid[3], mid[4], mid[5], mode}, true
}
