package catalog

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"hash"
	"io"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

const (
	FeedFormat        = "soundq-catalog-v1"
	TracklistFormat   = "soundq-tracklists-v1"
	MusicBrainzSchema = 31
	maxLine           = 1 << 20
	maxTracklistLine  = 16 << 20 // a whole box set
)

type Header struct {
	Format string `json:"format"`
	Schema int    `json:"schema"`
	Kind   string `json:"kind"`
	From   int64  `json:"from"`
	Revision
}

// Feed accepts one complete publication, not a prefix of a failed export.
// The consumer stages records privately until Read verifies the final receipt.
type Feed struct {
	Header
	Count   int64
	Digest  string
	reader  *bufio.Reader
	hash    hash.Hash
	maxLine int
}

func NewFeed(r io.Reader) (*Feed, error) { return newFeed(r, FeedFormat, maxLine) }

// NewTracklistFeed reads editions and their tracks, exported from the same
// mirror as a catalog snapshot. Read its rows with Lines.
func NewTracklistFeed(r io.Reader) (*Feed, error) {
	f, err := newFeed(r, TracklistFormat, maxTracklistLine)
	if err == nil && f.Kind != "snapshot" {
		err = errors.New("tracklists come only as a complete snapshot")
	}
	return f, err
}

func newFeed(r io.Reader, format string, maxLine int) (*Feed, error) {
	f := &Feed{reader: bufio.NewReaderSize(r, maxLine+1), hash: sha256.New(), maxLine: maxLine}
	b, err := f.line()
	if err != nil || decodeLine(b, &f.Header) != nil || f.Format != format || f.Schema != MusicBrainzSchema || f.AsOf.IsZero() || f.Sequence <= 0 ||
		!(f.Kind == "snapshot" && f.From == 0 || f.Kind == "delta" && f.From > 0 && f.From < f.Sequence) {
		return nil, errors.New("invalid catalog publication header")
	}
	f.hash.Write(b)
	return f, nil
}

func (f *Feed) line() ([]byte, error) {
	b, err := f.reader.ReadSlice('\n')
	if err != nil || len(b) > f.maxLine || !utf8.Valid(b) {
		return nil, errors.New("missing, truncated or oversized catalog line")
	}
	return b, nil
}

func decodeLine(b []byte, v any) error {
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	if err := dec.Decode(v); err != nil {
		return err
	}
	if len(bytes.TrimSpace(b[dec.InputOffset():])) != 0 {
		return errors.New("trailing data")
	}
	return nil
}

func (f *Feed) Read(stage func(Record) error) error {
	return f.Lines(func(b []byte) error {
		var row Record
		if decodeLine(b, &row) != nil || !row.valid(f.Kind == "delta") {
			return fmt.Errorf("invalid catalog row %d", f.Count+1)
		}
		if err := stage(row); err != nil {
			return fmt.Errorf("stage catalog row %d: %w", f.Count+1, err)
		}
		return nil
	})
}

// Lines passes on each row as written. A row is only valid until the next one.
func (f *Feed) Lines(stage func([]byte) error) error {
	for {
		b, err := f.line()
		if err != nil {
			return fmt.Errorf("catalog after %d rows: %w", f.Count, err)
		}
		if bytes.Contains(b, []byte(`"end"`)) {
			var footer struct {
				End    bool   `json:"end"`
				Count  *int64 `json:"count"`
				SHA256 string `json:"sha256"`
			}
			if decodeLine(b, &footer) == nil && footer.End {
				sum := hex.EncodeToString(f.hash.Sum(nil))
				if _, err = f.reader.ReadByte(); err != io.EOF || footer.Count == nil || *footer.Count != f.Count || footer.SHA256 != sum || (f.Kind == "snapshot" && f.Count == 0) {
					return errors.New("catalog publication incomplete or digest mismatch")
				}
				f.Digest = sum
				return nil
			}
		}
		if err := stage(b); err != nil {
			return err
		}
		f.hash.Write(b)
		f.Count++
	}
}

func validText(s string) bool {
	return len(s) <= 2048 && strings.TrimSpace(s) == s && strings.IndexFunc(s, unicode.IsControl) < 0
}
func validDate(s string) bool {
	if s == "" {
		return true
	}
	for _, layout := range []string{"2006-01-02", "2006-01", "2006"} {
		if len(s) == len(layout) {
			d, err := time.Parse(layout, s)
			return err == nil && d.Year() > 0
		}
	}
	return false
}

func (r Record) valid(delta bool) bool {
	if !ValidID(r.MBID) || (r.Kind != Song && r.Kind != Album && r.Kind != Artist) {
		return false
	}
	if r.Deleted {
		return delta && r.Title == "" && r.Artist == "" && r.Album == "" && r.Version == "" && r.DurationMS == 0 && r.Weight == 0 && r.ReleaseDate == "" && r.AlbumMBID == "" && len(r.ArtistMBIDs)+len(r.AlbumMBIDs)+len(r.RelatedMBIDs)+len(r.Aliases)+len(r.Credits)+len(r.SourceURLs) == 0
	}
	if r.Title == "" || !validText(r.Title) || !validText(r.Artist) || !validText(r.Album) || !validText(r.Version) || !validDate(r.ReleaseDate) || r.Weight < 0 || r.Weight > 1e9 || r.DurationMS < 0 || r.DurationMS > 2147483647 {
		return false
	}
	if len(r.Aliases) > 128 || len(r.Credits) > 128 || len(r.ArtistMBIDs) > 128 || len(r.SourceURLs) > 32 || len(r.AlbumMBIDs) > 512 || len(r.RelatedMBIDs) > 100 || (r.AlbumMBID != "" && !ValidID(r.AlbumMBID)) {
		return false
	}
	for _, ids := range [][]string{r.ArtistMBIDs, r.AlbumMBIDs, r.RelatedMBIDs} {
		for _, id := range ids {
			if !ValidID(id) {
				return false
			}
		}
	}
	for _, names := range [][]string{r.Aliases, r.Credits} {
		for _, s := range names {
			if s == "" || !validText(s) {
				return false
			}
		}
	}
	for _, s := range r.SourceURLs {
		if _, ok := Link(r.MBID, s, true); r.Kind != Song || len(s) > 2048 || !ok {
			return false
		}
	}
	return true
}
