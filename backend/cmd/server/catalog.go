package main

import (
	"context"
	"errors"
	"time"
	_ "time/tzdata" // minimal containers still need IANA daylight-saving rules

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/api"
	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/discovery"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
	"github.com/openmusicplayer/backend/internal/prowlarr"
	"github.com/openmusicplayer/backend/internal/textfold"
)

func catalogLocation(name string) (*time.Location, error) {
	if name == "" {
		return time.UTC, nil
	}
	zone, err := time.LoadLocation(name)
	if name == "Local" || err != nil {
		return nil, errors.New("CATALOG_TIMEZONE must be an IANA location or UTC")
	}
	return zone, nil
}

// This is called only by an explicit provider lookup, never while typing or
// preparing radio. The local projection has already grouped recording links.
func catalogLookup(read func(context.Context, uuid.UUID) (*musicbrainz.RecordingSource, error),
	find func(context.Context, discovery.RecordingFacts) ([]discovery.RecordingMatch, bool)) func(context.Context, catalog.Record) ([]catalog.Source, bool) {
	return func(ctx context.Context, row catalog.Record) ([]catalog.Source, bool) {
		if ctx.Err() != nil || row.Kind != catalog.Song || !catalog.ValidID(row.MBID) {
			return nil, true
		}
		var result []catalog.Source
		fresh, err := read(ctx, uuid.MustParse(row.MBID))
		partial := err != nil || fresh == nil
		if !partial {
			if !fresh.Audio {
				return nil, true
			}
			for _, raw := range fresh.URLs {
				if link, ok := catalog.Link(row.MBID, raw, true); ok {
					result = append(result, link)
				}
			}
			// The MBID is authoritative for explicit links. A changed or
			// disambiguated edition must not also get title-based guesses.
			if fresh.Version != "" || textfold.Words(fresh.Title) != textfold.Words(row.Title) ||
				(fresh.LengthMs > 0 && row.DurationMS > 0 && fresh.LengthMs != row.DurationMS) {
				return result, false
			}
		}
		credits := row.Credits
		if len(credits) == 0 && row.Artist != "" {
			credits = []string{row.Artist}
		}
		if ctx.Err() != nil || row.Version != "" || len(credits) == 0 {
			return result, partial || ctx.Err() != nil
		}
		if !partial {
			// The replica stores credited names first, then extra canonical names.
			// Do not use a superseded lead or an unknown credit to guess uploads.
			if len(fresh.Artists) == 0 || len(fresh.Artists) > len(credits) {
				return result, false
			}
			for i, name := range fresh.Artists {
				if textfold.Words(name) != textfold.Words(credits[i]) {
					return result, false
				}
			}
		}
		matches, incomplete := find(ctx, discovery.RecordingFacts{Title: row.Title, Artists: credits, LengthMs: row.DurationMS, Version: row.Version})
		for _, match := range matches {
			if link, ok := catalog.Link(row.MBID, match.URL, false); ok {
				link.UploadTitle, link.Uploader, link.DurationMS = match.Title, match.Uploader, match.DurationMs
				result = append(result, link)
			}
		}
		return result, partial || incomplete || ctx.Err() != nil
	}
}

// One disabled or incorrectly configured indexer must not take the catalog or
// server down. Only expose the capability when a complete client exists.
func catalogOffers(getenv func(string) string) (func(context.Context, string, string) ([]api.ReleaseOffer, bool, error), error) {
	client, err := prowlarr.NewFromEnv(mountedKey(getenv, "PROWLARR_API_KEY"))
	if err != nil || client == nil {
		return nil, err
	}
	return func(ctx context.Context, artist, album string) ([]api.ReleaseOffer, bool, error) {
		rows, partial, err := client.Offers(ctx, artist, album)
		if err != nil {
			return nil, true, err
		}
		result := make([]api.ReleaseOffer, len(rows))
		for i, row := range rows {
			result[i] = api.ReleaseOffer{Title: row.Title, Indexer: row.Indexer, SizeBytes: row.SizeBytes}
		}
		return result, partial, nil
	}, nil
}
