package discovery

import (
	"context"
	"slices"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/taste"
)

// IndexTastePicks uses the server's read-only snapshot without creating online
// artist links. Recheck the account and publication after the SQLite reads.
func IndexTastePicks(ctx context.Context, repo *db.CatalogRepository, idx *metadataindex.Index, user uuid.UUID, p taste.Profile, now time.Time) (taste.Picks, error) {
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	stamp := idx.Info().AsOf
	if stamp.After(now) {
		return taste.Picks{}, catalog.ErrUnavailable
	}
	fresh := now.Sub(stamp) < radarSnapshotLifetime
	artists := p.Index().Artists
	selected := idx.Selections()
	var seeds []catalog.Seed
	var records []catalog.Record
	// Missing or ambiguous credits need not consume the recording budget.
	for _, a := range artists[:min(len(artists), 128)] {
		name := a.Sample.Artist
		artist, found, err := idx.UniqueArtist(ctx, name)
		if err != nil {
			return taste.Picks{}, err
		}
		if !found || taste.Key(artist.Title) != taste.Key(name) {
			continue
		}
		rows, err := indexRecordings(ctx, selected, artist, stamp, fresh)
		if err != nil {
			return taste.Picks{}, err
		}
		seeds = append(seeds, catalog.Seed{Record: catalog.Record{Identity: catalog.Identity{ArtistMBIDs: []string{artist.MBID}}}})
		records = append(records, rows...)
		if len(seeds) == 32 {
			break
		}
	}
	current, hits, err := repo.EligibleTasteMetadata(ctx, user, p.Revision, records)
	if err != nil {
		return taste.Picks{}, err
	}
	if len(current.OnlineArtists) != 0 || !slices.Equal(p.Songs, current.Songs) {
		return taste.Picks{}, catalog.ErrChanged
	}
	page := current.Index().Rank(current.Revision, "index", now, seeds, hits)
	if !fresh {
		page.Releases = []catalog.Entry{}
	}
	if len(page.Songs)+len(page.Releases) == 0 {
		return taste.Empty(current.Revision, "none", "no_catalog"), nil
	}
	page.IndexAsOf = &stamp
	// Older clients strictly validate each pick's fields. Send only the final
	// visible MBIDs alongside the shelves, never the shortlist or artist seeds.
	page.IndexRefs = make(map[string]string, len(page.Songs)+len(page.Releases))
	for _, shelf := range [][]catalog.Entry{page.Songs, page.Releases} {
		for _, item := range shelf {
			ref, err := selected.Reference(item.MBID)
			if err != nil {
				return taste.Picks{}, err
			}
			page.IndexRefs[item.MBID] = ref
		}
	}
	return page, nil
}

func indexRecordings(ctx context.Context, idx *metadataindex.Selections, artist catalog.Record, stamp time.Time, fresh bool) ([]catalog.Record, error) {
	rows, err := idx.RecordingsByArtist(ctx, artist.MBID, 32)
	if err != nil {
		return nil, err
	}
	if fresh {
		recent, err := idx.Recent(ctx, []string{artist.MBID}, stamp.AddDate(0, 0, -taste.ReleaseDays), stamp, 10)
		if err != nil {
			return nil, err
		}
		rows = append(rows, recent.Rows...)
	}
	through := stamp.Format(time.DateOnly)
	credit := taste.Key(artist.Title)
	out := rows[:0]
	for _, row := range rows {
		if row.Kind == catalog.Song && row.Title != "" && row.ReleaseDate <= through &&
			len(row.ArtistMBIDs) == 1 && row.ArtistMBIDs[0] == artist.MBID && taste.Key(row.Artist) == credit {
			out = append(out, row)
		}
	}
	return out, nil
}
