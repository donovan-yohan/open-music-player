package lyrics

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
	"reflect"
	"slices"
	"strconv"
	"strings"
)

type amllRow struct {
	ID      int64    `json:"id"`
	Format  string   `json:"format"`
	ISRCs   []string `json:"isrcs"`
	Titles  []string `json:"musicNames"`
	Artists []string `json:"artistNames"`
	Albums  []string `json:"albumNames"`
	TTML    string   `json:"lyrics"`
}

func (r *Resolver) resolveAMLL(ctx context.Context, sig signature, codes []string) (Track, error) {
	var selected Track
	for _, code := range codes {
		track, err := r.amllByISRC(ctx, sig, code)
		if errors.Is(err, ErrNotFound) {
			continue
		}
		if err != nil {
			return Track{}, err
		}
		if selected.ProviderID != "" && !reflect.DeepEqual(selected, track) {
			return Track{}, ErrNotFound
		}
		selected = track
	}
	if selected.ProviderID == "" {
		return Track{}, ErrNotFound
	}
	return selected, nil
}

func (r *Resolver) amllByISRC(ctx context.Context, sig signature, code string) (Track, error) {
	raw, err := r.get(ctx, r.amllURL, url.Values{"isrc": {code}}, &r.amllLimit)
	if err != nil {
		return Track{}, err
	}
	var envelope struct {
		Status int      `json:"status"`
		Data   *amllRow `json:"data"`
	}
	if json.Unmarshal(raw, &envelope) != nil || envelope.Status != http.StatusOK || envelope.Data == nil {
		return Track{}, ErrUnavailable
	}
	row := envelope.Data
	if row.ID <= 0 || row.ID > providerIDMax || row.Format != "ttml" || !validMetadataList(row.Titles) || !validMetadataList(row.Artists) || !validMetadataList(row.Albums) || len(row.ISRCs) > 32 {
		return Track{}, ErrUnavailable
	}
	for _, isrc := range row.ISRCs {
		if !isrcPattern.MatchString(isrc) {
			return Track{}, ErrUnavailable
		}
	}
	if !slices.Contains(row.ISRCs, code) || !matchesAny(row.Titles, sig.title) || !amllArtistMatches(row.Artists, sig.artist) || (sig.album != "" && !matchesAny(row.Albums, sig.album)) {
		return Track{}, ErrNotFound
	}
	lines, duration, err := parseTTML(row.TTML, sig.durationMS)
	if err != nil {
		return Track{}, ErrUnavailable
	}
	// AMLL has no API track duration. Require the explicit TTML body
	// duration, never the timestamp of the final lyric or a search estimate.
	if len(lines) == 0 || !sig.durationCompatible(duration) {
		return Track{}, ErrNotFound
	}
	return Track{Provider: "amll", ProviderID: strconv.FormatInt(row.ID, 10), Match: "isrc", Timing: fidelity(lines), Lines: lines}, nil
}

func validMetadataList(values []string) bool {
	if len(values) > 16 {
		return false
	}
	for _, v := range values {
		if !boundedMetadata(v) {
			return false
		}
	}
	return true
}

func matchesAny(values []string, want string) bool {
	for _, value := range values {
		if identity(value) == want {
			return true
		}
	}
	return false
}

func amllArtistMatches(names []string, want string) bool {
	// No subset matching of credits: artist lists must be identical aliases
	// under normalization or reproduce the complete requested credit.
	if len(names) == 0 {
		return false
	}
	for _, v := range names {
		if identity(v) != want {
			return identity(strings.Join(names, ", ")) == want
		}
	}
	return true
}
