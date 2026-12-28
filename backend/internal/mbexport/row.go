// Package mbexport projects a MusicBrainz replica into SoundQ catalog v1 batches.
package mbexport

import (
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/preview"
	"github.com/openmusicplayer/backend/internal/validators"
)

type header struct {
	Format   string    `json:"format"`
	Schema   int       `json:"schema"`
	Kind     string    `json:"kind"`
	From     int64     `json:"from"`
	Sequence int64     `json:"sequence"`
	AsOf     time.Time `json:"asOf"`
}

type row struct {
	Kind        string   `json:"kind"`
	MBID        string   `json:"mbid"`
	Deleted     bool     `json:"deleted,omitempty"`
	Title       string   `json:"title,omitempty"`
	Artist      string   `json:"artist,omitempty"`
	ArtistMBIDs []string `json:"artistMbids,omitempty"`
	Credits     []string `json:"credits,omitempty"`
	Album       string   `json:"album,omitempty"`
	AlbumMBID   string   `json:"albumMbid,omitempty"`
	AlbumMBIDs  []string `json:"albumMbids,omitempty"`
	Version     string   `json:"version,omitempty"`
	DurationMS  int      `json:"durationMs,omitempty"`
	ReleaseDate string   `json:"releaseDate,omitempty"`
	Aliases     []string `json:"aliases,omitempty"`
	SourceURLs  []string `json:"sourceUrls,omitempty"`
	Weight      int      `json:"weight,omitempty"`
}

type footer struct {
	End    bool   `json:"end"`
	Count  int64  `json:"count"`
	SHA256 string `json:"sha256"`
}

// Stats is returned only after the read transaction and the complete stream succeed.
type Stats struct {
	Sequence int64
	Count    int64
	Limited  int64 // Rows that hit a text or collection limit.
}

type credit struct{ GID, Name, Canonical string }
type date [3]int
type placement struct {
	GID, Name string
	First     date
	Editions  int
}

type source struct {
	row
	SortName string
	Members  []credit
	Groups   []placement
	First    date
}

func (d date) format() string {
	y, m, day := d[0], d[1], d[2]
	if y < 1 || y > 9999 {
		return ""
	}
	if m == 0 && day == 0 {
		return fmt.Sprintf("%04d", y)
	}
	if m < 1 || m > 12 {
		return ""
	}
	if day == 0 {
		return fmt.Sprintf("%04d-%02d", y, m)
	}
	t := time.Date(y, time.Month(m), day, 0, 0, 0, 0, time.UTC)
	if t.Day() != day {
		return ""
	}
	return t.Format(time.DateOnly)
}

func validID(raw string) bool {
	id, err := uuid.Parse(raw)
	return err == nil && id != uuid.Nil && id.String() == raw
}

// Direct links are for external opening only. Do not promote generic videos,
// resolve short links, or strip access parameters from private links.
func directURL(raw string) string {
	if len(raw) <= 2048 && ((strings.HasPrefix(raw, "https://music.youtube.com/watch?") && preview.CanonicalSourceType(raw) == validators.SourceYouTube) ||
		(strings.HasPrefix(raw, "https://soundcloud.com/") && preview.CanonicalSourceType(raw) == validators.SourceSoundCloud)) {
		return raw
	}
	return ""
}

func (s source) project() (row, bool, error) {
	limited := len(s.Members) > 128 || len(s.Groups) > 512 || len(s.Aliases) > 128 || len(s.SourceURLs) > 32
	clean := func(raw string) string {
		if len(raw) > 2048 && utf8.RuneCountInString(raw) >= 2049 {
			limited = true
		}
		text := strings.Join(strings.FieldsFunc(raw, func(r rune) bool { return unicode.IsSpace(r) || unicode.IsControl(r) }), " ")
		if len(text) > 2048 {
			limited = true
			text = text[:2048]
			for !utf8.ValidString(text) {
				text = text[:len(text)-1]
			}
			return strings.TrimSpace(text)
		}
		return text
	}
	add := func(list *[]string, v string, limit int) {
		if v == "" || slices.Contains(*list, v) {
			return
		}
		if len(*list) == limit {
			limited = true
			return
		}
		*list = append(*list, v)
	}
	// PostgreSQL btrim permits e.g. a non-breaking or ideographic space.
	// Keep that MBID addressable on both snapshots and deltas. Truly empty
	// required fields still indicate a broken mirror, not an untitled work.
	label := func(raw, fallback string) string {
		text := clean(raw)
		if text == "" && strings.Trim(raw, " ") != "" && strings.TrimSpace(raw) == "" {
			limited = true
			return fallback
		}
		return text
	}
	r := s.row
	unnamed := "[untitled]"
	if r.Kind == "artist" {
		unnamed = "[unnamed artist]"
	}
	r.Title, r.Artist, r.Version = label(r.Title, unnamed), label(r.Artist, "[unnamed artist]"), clean(r.Version)
	if !validID(r.MBID) || r.Title == "" || r.DurationMS < 0 || r.DurationMS > 2147483647 {
		return row{}, false, errors.New("invalid catalog identity, title or duration")
	}
	r.Aliases = nil
	for _, raw := range append(s.Aliases, s.SortName) {
		if alias := clean(raw); alias != r.Title {
			add(&r.Aliases, alias, 128)
		}
	}
	if r.Kind != "artist" && (len(s.Members) == 0 || r.Artist == "") {
		return row{}, false, errors.New("missing artist credit")
	}
	members := s.Members[:min(len(s.Members), 128)]
	for _, c := range members {
		if !validID(c.GID) {
			return row{}, false, errors.New("invalid credited artist ID")
		}
		add(&r.ArtistMBIDs, c.GID, 128)
		add(&r.Credits, clean(c.Name), 128)
	}
	for _, c := range members {
		add(&r.Credits, clean(c.Canonical), 128)
	}
	for _, g := range s.Groups {
		if !validID(g.GID) {
			return row{}, false, errors.New("invalid release group ID")
		}
		if r.AlbumMBID == "" {
			r.AlbumMBID, r.Album, s.First = g.GID, label(g.Name, "[untitled]"), g.First
		}
		add(&r.AlbumMBIDs, g.GID, 512)
		r.Weight += g.Editions
	}
	r.ReleaseDate = s.First.format()
	r.SourceURLs = nil
	for _, raw := range s.SourceURLs {
		add(&r.SourceURLs, directURL(raw), 32)
	}
	return r, limited, nil
}
