package db

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/taste"
)

const maxSeedRecordings = 8

// Resolve one representative song per artist. Folded keys narrow the search;
// only exact titles and credits count. Don't pick an edition when several fit.
func tasteSeeds(ctx context.Context, tx *sql.Tx, index taste.Index, excluded, blocked []string) ([]catalog.Seed, error) {
	artists := index.Artists[:min(32, len(index.Artists))]
	var titles, names, creditTerms []string
	for _, a := range artists {
		title, _ := (catalog.Record{Identity: catalog.Identity{Title: a.Sample.Title}}).Keys()
		name, terms := (catalog.Record{Identity: catalog.Identity{Title: a.Sample.Artist}}).Keys()
		titles = append(titles, title)
		names = append(names, name)
		creditTerms = append(creditTerms, strings.Join(terms, " "))
	}
	// The importer builds terms with the same Go fold. PostgreSQL lower() can
	// discard a namesake under LC_CTYPE=C before resolveTasteSeed sees it.
	rows, err := tx.QueryContext(ctx, `SELECT a.n-1,m.record FROM unnest($1::text[],$2::text[],$3::text[]) WITH ORDINALITY a(title,name,credit_terms,n)
 CROSS JOIN LATERAL (
  (SELECT record FROM catalog_entries WHERE kind='song' AND title_key=a.title
    AND tsvector_to_array(terms) @> string_to_array(a.credit_terms,' ')
    ORDER BY weight DESC,mbid LIMIT $4)
  UNION ALL (SELECT record FROM catalog_entries WHERE kind='artist' AND title_key=a.name ORDER BY weight DESC,mbid LIMIT 2)
 ) m`, pq.Array(titles), pq.Array(names), pq.Array(creditTerms), maxSeedRecordings+1)
	if err != nil {
		return nil, fmt.Errorf("query taste seeds: %w", err)
	}
	defer rows.Close()
	matches := make([][]catalog.Record, len(artists))
	for rows.Next() {
		var n int
		var raw []byte
		var rec catalog.Record
		if err = rows.Scan(&n, &raw); err != nil {
			return nil, fmt.Errorf("scan taste seed: %w", err)
		}
		if err = json.Unmarshal(raw, &rec); err != nil {
			return nil, fmt.Errorf("decode taste seed: %w", err)
		}
		matches[n] = append(matches[n], rec)
	}
	if err = rows.Err(); err != nil {
		return nil, fmt.Errorf("read taste seeds: %w", err)
	}
	var seeds []catalog.Seed
	for n, records := range matches {
		// Resolve ambiguity before applying feedback. Hiding one of two artists
		// with the same name does not establish the identity of the other one.
		seed, ok := resolveTasteSeed(artists[n].Sample, records)
		if !ok || slices.Contains(excluded, seed.MBID) || slices.Contains(blocked, seed.ArtistMBIDs[0]) {
			continue
		}
		seed.FromLibrary = artists[n].FromLibrary
		seeds = append(seeds, seed)
	}
	return seeds, nil
}

func resolveTasteSeed(sample taste.Song, records []catalog.Record) (catalog.Seed, bool) {
	var artists, songs []catalog.Record
	var recordings int
	for _, r := range records {
		if r.Kind == catalog.Artist {
			artists = append(artists, r)
			continue
		}
		// A punctuation variant can take the last slot ahead of a namesake.
		recordings++
		if recordings > maxSeedRecordings {
			return catalog.Seed{}, false
		}
		if taste.Key(r.Title) == taste.Key(sample.Title) && taste.Key(r.Artist) == taste.Key(sample.Artist) {
			songs = append(songs, r)
		}
	}
	switch {
	case len(songs) == 0:
		if len(artists) != 1 || taste.Key(artists[0].Title) != taste.Key(sample.Artist) {
			return catalog.Seed{}, false
		}
		return artistOnlySeed(artists[0].MBID, sample.Artist), true
	case len(songs[0].ArtistMBIDs) != 1:
		return catalog.Seed{}, false
	case len(songs) == 1 && songs[0].Version == "":
		return catalog.Seed{Record: songs[0]}, true
	default:
		for _, s := range songs[1:] {
			if !slices.Equal(s.ArtistMBIDs, songs[0].ArtistMBIDs) {
				return catalog.Seed{}, false
			}
		}
		return artistOnlySeed(songs[0].ArtistMBIDs[0], sample.Artist), true
	}
}

func artistOnlySeed(id, name string) catalog.Seed {
	return catalog.Seed{Record: catalog.Record{Identity: catalog.Identity{Artist: name, ArtistMBIDs: []string{id}}}}
}

// A catalog publication and the listener's snapshot, feedback and current
// memberships share one read. No provider lookup occurs in this transaction.
func (r *CatalogRepository) TastePicks(ctx context.Context, user uuid.UUID, revision, algorithm string, now time.Time) (taste.Picks, error) {
	picks := taste.Empty(revision, "catalog", "empty")
	_, err := r.read(ctx, func(tx *sql.Tx) error {
		p, err := readListeningTaste(ctx, tx, user)
		if err != nil {
			return err
		}
		if p.Revision != revision {
			return catalog.ErrChanged
		}
		if len(p.Songs) == 0 {
			picks = taste.Empty(revision, "none", "no_profile")
			return nil
		}
		index := p.Index()
		excluded, blocked, err := recommendationFilters(ctx, tx, user)
		if err != nil {
			return fmt.Errorf("load taste filters: %w", err)
		}
		seeds, err := tasteSeeds(ctx, tx, index, excluded, blocked)
		if err != nil || len(seeds) == 0 {
			return err
		}
		if err = expandCatalogSeeds(ctx, tx, seeds, algorithm); err != nil {
			return fmt.Errorf("expand taste seeds: %w", err)
		}
		artists, recordings, groups := []string{}, []string{}, []string{}
		for _, s := range seeds {
			if s.MBID != "" {
				excluded = append(excluded, s.MBID)
			}
			artists = append(artists, s.ArtistMBIDs...)
			artists = append(artists, s.Neighbors...)
			recordings = append(recordings, s.RelatedMBIDs...)
			groups = append(groups, s.Groups()...)
		}
		// Give smaller artists and new releases space before hydrating the
		// bounded result set. Never scan a user's play history to fill it.
		rows, err := tx.QueryContext(ctx, `WITH shortlist AS MATERIALIZED (
 SELECT e.mbid FROM catalog_entries e WHERE e.kind='song'
  AND (e.artist_ids && $2::uuid[] OR e.mbid=ANY($3::uuid[]) OR e.album_ids && $4::uuid[])
  AND NOT(e.mbid=ANY($5::uuid[])) AND NOT(e.artist_ids && $6::uuid[])
  AND (e.released_on IS NULL OR e.released_on<=$7::date)
  AND NOT EXISTS(SELECT 1 FROM user_library l JOIN tracks t ON t.id=l.track_id WHERE l.user_id=$1 AND t.mb_recording_id=e.mbid)
 ORDER BY row_number() OVER(PARTITION BY e.artist_ids[1],COALESCE(e.released_on>=$8::date,false)
   ORDER BY CASE WHEN e.released_on>=$8::date THEN e.released_on END DESC NULLS LAST,
     e.mbid=ANY($3::uuid[]) DESC,e.weight DESC,e.released_on DESC NULLS LAST,e.mbid),
   e.mbid=ANY($3::uuid[]) DESC,e.weight DESC,e.mbid LIMIT 512
 ) SELECT `+catalogHitColumns+` FROM shortlist s JOIN catalog_entries e ON e.kind='song' AND e.mbid=s.mbid `+catalogAvailability,
			user, pq.Array(artists), pq.Array(recordings), pq.Array(groups), pq.Array(excluded), pq.Array(blocked), now.Format(time.DateOnly), now.AddDate(0, 0, 1-taste.ReleaseDays).Format(time.DateOnly))
		if err != nil {
			return fmt.Errorf("query personal picks: %w", err)
		}
		hits, err := readHits(rows)
		if err != nil {
			return fmt.Errorf("read personal picks: %w", err)
		}
		picks = index.Rank(revision, "catalog", now, seeds, hits)
		return nil
	})
	if err != nil {
		return picks, fmt.Errorf("read taste snapshot: %w", err)
	}
	return picks, nil
}
