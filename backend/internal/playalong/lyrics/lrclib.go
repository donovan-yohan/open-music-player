package lyrics

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"math"
	"net/url"
	"reflect"
	"strconv"
	"strings"

	"golang.org/x/text/unicode/norm"
)

const lrSearchMax = 20
const providerIDMax = 1<<53 - 1

type lrRow struct {
	ID           int64   `json:"id"`
	Title        string  `json:"trackName"`
	Artist       string  `json:"artistName"`
	Album        string  `json:"albumName"`
	Duration     float64 `json:"duration"`
	Instrumental *bool   `json:"instrumental"`
	LRC          string  `json:"syncedLyrics"`
	YAML         string  `json:"lyricsfile"`
}

func (r *Resolver) resolveLRCLIB(ctx context.Context, req Request, sig signature) (Track, error) {
	// v1 search is a bounded lookup of existing rows. A single best-match
	// signature response cannot show a competing cut. V1 also avoids a
	// second full-document dispatch to fetch lyrics by selected ID.
	q := url.Values{"track_name": {nativeQuery(req.Title)}, "artist_name": {nativeQuery(req.Artist)}}
	if sig.album != "" {
		q.Set("album_name", nativeQuery(req.Album))
	}
	body, err := r.get(ctx, r.lrURL, q, &r.lrLimit)
	if err != nil {
		return Track{}, err
	}
	dec := json.NewDecoder(bytes.NewReader(body))
	if tok, err := dec.Token(); err != nil || tok != json.Delim('[') {
		return Track{}, ErrUnavailable
	}
	var candidate *lrRow
	ambiguous := false
	count := 0
	for ; dec.More(); count++ {
		if count >= lrSearchMax || ctx.Err() != nil {
			return Track{}, ErrUnavailable
		}
		var row lrRow
		if dec.Decode(&row) != nil || !row.valid() {
			return Track{}, ErrUnavailable
		}
		if !sig.matches(row.Title, row.Artist, row.Album) || !sig.durationCompatible(row.durationMS()) {
			continue
		}
		if candidate != nil && !reflect.DeepEqual(*candidate, row) {
			ambiguous = true
		}
		if candidate == nil {
			candidate = &row
		}
	}
	if tok, err := dec.Token(); err != nil || tok != json.Delim(']') {
		return Track{}, ErrUnavailable
	}
	if _, err := dec.Token(); err != io.EOF {
		return Track{}, ErrUnavailable
	}
	// No pagination: a saturated result set can't establish uniqueness.
	if candidate == nil || ambiguous || count == lrSearchMax || (sig.instrumental && !*candidate.Instrumental) {
		return Track{}, ErrNotFound
	}
	return candidate.track(sig)
}

func nativeQuery(s string) string { return strings.Join(strings.Fields(norm.NFKC.String(s)), " ") }

func (row lrRow) valid() bool {
	return row.ID > 0 && row.ID <= providerIDMax && row.Instrumental != nil && boundedMetadata(row.Title) && boundedMetadata(row.Artist) && boundedMetadata(row.Album) &&
		identity(row.Title) != "" && identity(row.Artist) != "" && row.Duration >= 1 && row.Duration <= maxDurationMS/1000
}

func (row lrRow) durationMS() int { return int(math.Round(row.Duration * 1000)) }

func (row lrRow) track(sig signature) (Track, error) {
	track := Track{Provider: "lrclib", ProviderID: strconv.FormatInt(row.ID, 10), Match: "metadata"}
	if row.YAML != "" {
		doc, err := parseLyricsfile(row.YAML, sig.durationMS)
		// A timed attachment cannot override the search row's identity.
		// A legitimately omitted optional album/duration inherits row evidence.
		if err != nil || !boundedMetadata(doc.Title) || !boundedMetadata(doc.Artist) || !boundedMetadata(doc.Album) ||
			identity(doc.Title) != sig.title || identity(doc.Artist) != sig.artist ||
			(doc.Album != "" && identity(doc.Album) != identity(row.Album)) ||
			(doc.DurationMS != 0 && (!sig.durationCompatible(doc.DurationMS) || absMS(doc.DurationMS-row.durationMS()) > maxKnownReleaseDeltaMS)) ||
			doc.Instrumental != *row.Instrumental {
			return Track{}, ErrUnavailable
		}
		track.Lines = doc.Lines
	}
	if *row.Instrumental {
		if strings.TrimSpace(row.LRC) != "" {
			return Track{}, ErrUnavailable
		}
		track.Instrumental, track.Lines = true, []Line{}
		return track, nil
	}
	if len(track.Lines) == 0 && row.LRC != "" {
		lines, err := parseLRC(row.LRC, sig.durationMS)
		if err != nil {
			return Track{}, ErrUnavailable
		}
		track.Lines = lines
	}
	if len(track.Lines) == 0 {
		return Track{}, ErrNotFound
	}
	track.Timing = fidelity(track.Lines)
	return track, nil
}

func absMS(n int) int {
	if n < 0 {
		return -n
	}
	return n
}
