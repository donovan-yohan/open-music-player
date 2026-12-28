package prowlarr

import (
	"bytes"
	"encoding/json"
	"regexp"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"

	"golang.org/x/text/unicode/norm"

	"github.com/openmusicplayer/backend/internal/textfold"
)

// Ignore URLs, hashes, GUIDs and all other acquisition fields on decode.
type release struct {
	Title      string `json:"title"`
	Indexer    string `json:"indexer"`
	IndexerID  int32  `json:"indexerId"`
	Size       int64  `json:"size"`
	Categories [16]struct {
		ID int `json:"id"`
	} `json:"categories"`
}

var (
	unsafeLabel = regexp.MustCompile(`(?i)[<>=@\\]|//|%[a-f0-9]{2}|www\.|(?:https?|magnet|mailto|ftp|javascript|data|file|urn):|` +
		`\b(?:authorization|bearer|api[ _-]?key|pass[ _-]?key|password|token|secret|cookie|btih|btmh)\b|[a-z0-9_-]{32,}|` +
		`\.(?:com|net|org|io|test|example|invalid|local)\b|\.[a-z]{2,}/|(?:\d{1,3}\.){3}\d{1,3}|[a-z0-9.\]]:\d{2,5}\b`)
	year   = regexp.MustCompile(`^(?:19|20)[0-9]{2}$`)
	format = regexp.MustCompile(`^(?:flac|mp3|aac|alac|wav|ogg|opus|cd|[1-9]cd|vinyl|web|lossless|digital|[12][46]bit|320kbps|v0)$`)
)

func (c *Client) safeText(value string, maxBytes int) bool {
	if len(value) > maxBytes || strings.TrimSpace(value) == "" || !utf8.ValidString(value) || strings.ContainsFunc(value, func(r rune) bool {
		return !unicode.IsPrint(r) || r == utf8.RuneError
	}) {
		return false
	}
	folded := norm.NFKC.String(value)
	return !unsafeLabel.MatchString(folded) && !strings.Contains(strings.ToLower(folded), strings.ToLower(c.key))
}

// Require both complete names in order, not just overlapping search terms.
// A release year sometimes sits between artist and album. Do not interpret a
// sequel ("Album 2") as the selected album ("Album").
func matchesAlbum(title, artist, album string) bool {
	rest, ok := strings.CutPrefix(textfold.Words(title), artist+" ")
	if !ok {
		return false
	}
	if first, tail, ok := strings.Cut(rest, " "); ok && year.MatchString(first) && !strings.HasPrefix(rest+" ", album+" ") {
		rest = tail
	}
	suffix, ok := strings.CutPrefix(rest+" ", album+" ")
	if !ok {
		return false
	}
	label, _, _ := strings.Cut(suffix, " ")
	return label == "" || year.MatchString(label) || format.MatchString(label)
}

func (r *release) music() bool {
	for _, cat := range r.Categories {
		switch cat.ID {
		case 3000, 3010, 3040, 3050, 3060:
			return true
		}
	}
	return false
}

func (c *Client) decodeOffers(data []byte, artist, album string) ([]Offer, bool, error) {
	dec := json.NewDecoder(bytes.NewReader(data))
	if start, err := dec.Token(); err != nil || start != json.Delim('[') || !utf8.Valid(data) || !json.Valid(data) {
		return nil, true, errUnavailable
	}
	offers := []Offer{}
	partial := false
	seen := make(map[Offer]bool)
	for i := 0; dec.More(); i++ {
		var row release
		if i >= searchLimit || dec.Decode(&row) != nil {
			return nil, true, errUnavailable
		}
		if !slices.Contains(c.indexers, row.IndexerID) || !row.music() {
			continue
		}
		if row.Size <= 0 || !c.safeText(row.Title, 512) || !c.safeText(row.Indexer, 128) {
			partial = true
			continue
		}
		if !matchesAlbum(row.Title, artist, album) {
			continue
		}
		offer := Offer{Title: strings.TrimSpace(row.Title), Indexer: strings.TrimSpace(row.Indexer), SizeBytes: row.Size}
		if !seen[offer] {
			seen[offer] = true
			offers = append(offers, offer)
		}
	}
	return offers, partial, nil
}
