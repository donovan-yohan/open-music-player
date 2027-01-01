package db

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/radio"
	"github.com/openmusicplayer/backend/internal/taste"
)

// radioDiscovery shares the validated seed snapshot. An index match is a
// suggestion only, not evidence that a particular source can be played.
func (r *LibraryRepository) radioDiscovery(ctx context.Context, tx *sql.Tx, user uuid.UUID, w radioWindow, seeds []radio.Seed, index *metadataindex.Index) ([]catalog.Record, error) {
	c := w.request.Context()
	if index == nil || c.Kind == "" || c.Sources == "library" || index.Info().AsOf.After(time.Now()) {
		return nil, nil
	}
	var artists []radio.Features
	for _, s := range seeds {
		if s.Features.VerifiedArtistID == uuid.Nil {
			artists = append(artists, s.Features)
			continue
		}
		for id := range s.Features.VerifiedArtists {
			artists = append(artists, radio.Features{VerifiedArtistID: id})
		}
	}
	for _, g := range w.groups[:min(len(w.groups), radio.MaxSeeds)] {
		artists = append(artists, g.Features)
	}
	for _, s := range w.selected {
		for _, id := range s.Neighbors[:min(len(s.Neighbors), 4)] {
			if catalog.ValidID(id) {
				artists = append(artists, radio.Features{VerifiedArtistID: uuid.MustParse(id)})
			}
		}
	}
	if c.Kind == "library" && len(artists) == 0 && len(w.profile.Artists) == 0 {
		// A new listener may have a Library but no plays, favorites or imports.
		rows, err := tx.QueryContext(ctx, `WITH recent AS MATERIALIZED (
    SELECT track_id FROM user_library WHERE user_id=$1 ORDER BY track_id DESC LIMIT 32
  ) SELECT COALESCE(t.artist,''), CASE WHEN t.mb_verified THEN t.mb_artist_id END
    FROM recent JOIN tracks t ON t.id=recent.track_id
    WHERE t.private_owner_id IS NULL OR t.private_owner_id=$1 ORDER BY t.id DESC`, user)
		if err != nil {
			return nil, fmt.Errorf("read library discovery artists: %w", err)
		}
		defer rows.Close()
		for rows.Next() {
			var f radio.Features
			var id uuid.NullUUID
			if err := rows.Scan(&f.Artist, &id); err != nil {
				return nil, err
			}
			f.VerifiedArtistID = id.UUID
			artists = append(artists, f)
		}
		if err := rows.Err(); err != nil {
			return nil, err
		}
	}
	records, err := w.discoveryPostings(ctx, index, artists)
	if err != nil || len(records) == 0 {
		return nil, err
	}
	var ids, titles, credits []string
	for _, rec := range records {
		ids = append(ids, rec.MBID)
		titles = append(titles, rec.Title)
		credits = append(credits, rec.Artist)
	}
	// Even an unverified recording ID suppresses a duplicate. Without an ID,
	// conservatively omit matching credits and titles, never infer ownership.
	var hidden []string
	err = tx.QueryRowContext(ctx, `WITH pool AS MATERIALIZED (
   SELECT * FROM unnest($2::uuid[], $3::text[], $4::text[]) AS p(mbid,title,artist)
 ), omitted AS MATERIALIZED (
   SELECT lower(trim(t.title)) AS title,lower(trim(t.artist)) AS artist
   FROM user_library l JOIN tracks t ON t.id=l.track_id
   WHERE l.user_id=$1 AND l.track_id=ANY($6::bigint[])
     AND (t.private_owner_id IS NULL OR t.private_owner_id=$1)
 ), matches AS NOT MATERIALIZED (
   SELECT p.mbid,t.id FROM pool p JOIN tracks t ON t.mb_recording_id=p.mbid
   UNION ALL
   SELECT p.mbid,t.id FROM pool p JOIN tracks t ON t.title=p.title AND lower(trim(t.artist))=lower(trim(p.artist))
   WHERE t.mb_recording_id IS NULL OR NOT t.mb_verified
 ) SELECT ARRAY(
   SELECT m.mbid FROM matches m JOIN user_library l ON l.user_id=$1 AND l.track_id=m.id
   UNION SELECT m.mbid FROM matches m JOIN playlist_tracks pt ON pt.playlist_id=$5 AND pt.track_id=m.id
   UNION SELECT p.mbid FROM pool p JOIN omitted o ON lower(trim(p.title))=o.title AND lower(trim(p.artist))=o.artist
   UNION SELECT p.mbid FROM pool p JOIN radio_media m ON m.recording_id=p.mbid
     JOIN catalog_source_rejections x ON x.user_id=$1 AND x.recording_id=p.mbid AND x.source_id IN (m.source_id,m.provider_source)
 )`, user, pq.Array(ids), pq.Array(titles), pq.Array(credits), c.PlaylistID,
		pq.Array(append(w.request.Exclusions(), w.seedIDs...))).Scan(pq.Array(&hidden))
	if err != nil {
		return nil, fmt.Errorf("filter radio discovery: %w", err)
	}
	records = slices.DeleteFunc(records, func(rec catalog.Record) bool { return slices.Contains(hidden, rec.MBID) })
	return records[:min(len(records), radio.CandidateLimit)], nil
}

// Keep the same evidence window across offsets. Rotate within each artist on
// refresh and interleave before the cap so one deep discography cannot fill it.
func (w radioWindow) discoveryPostings(ctx context.Context, index *metadataindex.Index, artists []radio.Features) ([]catalog.Record, error) {
	const maxArtists = 16
	const perArtist = 32
	c := w.request.Context()
	contextCount := len(artists)
	for _, a := range w.profile.Artists[:min(len(w.profile.Artists), 32)] {
		artists = append(artists, radio.Features{Artist: a.Sample.Artist})
	}
	seen := map[string]bool{c.SeedMBID: true}
	for _, ids := range [][]string{w.excluded, c.ExcludeMBIDs} {
		for _, id := range ids {
			seen[id] = true
		}
	}
	selected := index.Selections()
	through := index.Info().AsOf.UTC().Format(time.DateOnly)
	// Keep the alternating artist lookup budget, but interleave the returned
	// songs within evidence tiers before the candidate and remaining-room caps.
	var contextBatches, libraryBatches, importBatches [][]catalog.Record
	var queried []string
	for n, f := range artists[:min(len(artists), 64)] {
		if len(queried) == maxArtists {
			break
		}
		id := f.VerifiedArtistID.String()
		var name string
		if f.VerifiedArtistID == uuid.Nil {
			if len(f.Artist) > 512 {
				continue
			}
			name = taste.Key(f.Artist)
			if slices.Contains(radio.ArtistPlaceholders(), name) {
				continue
			}
			artist, ok, err := index.UniqueArtist(ctx, f.Artist)
			if err != nil {
				return nil, err
			}
			if !ok || taste.Key(artist.Title) != name {
				continue
			}
			id = artist.MBID
		}
		if slices.Contains(w.blocked, id) || slices.Contains(queried, id) {
			continue
		}
		queried = append(queried, id)
		if name == "" {
			canonical, err := index.ArtistName(ctx, id)
			if errors.Is(err, sql.ErrNoRows) {
				continue
			}
			if err != nil {
				return nil, err
			}
			name = taste.Key(canonical)
			if slices.Contains(radio.ArtistPlaceholders(), name) {
				continue
			}
		}
		rows, err := selected.RecordingsByArtist(ctx, id, 2*perArtist)
		if err != nil {
			return nil, err
		}
		usable := rows[:0]
		for _, rec := range rows {
			if rec.Kind != catalog.Song || !catalog.ValidID(rec.MBID) || seen[rec.MBID] || strings.TrimSpace(rec.Title) == "" ||
				rec.DurationMS <= 0 || rec.DurationMS > 600_000 || rec.ReleaseDate > through ||
				len(rec.ArtistMBIDs) != 1 || rec.ArtistMBIDs[0] != id || taste.Key(rec.Artist) != name {
				continue
			}
			seen[rec.MBID] = true
			usable = append(usable, rec)
		}
		switch {
		case n < contextCount:
			contextBatches = append(contextBatches, usable)
		case w.profile.LibraryArtist(name):
			libraryBatches = append(libraryBatches, usable)
		default:
			importBatches = append(importBatches, usable)
		}
	}
	var out []catalog.Record
	for _, batches := range [][][]catalog.Record{contextBatches, libraryBatches, importBatches} {
		for i := range perArtist {
			for _, batch := range batches {
				if i < len(batch) {
					out = append(out, batch[(int(c.Variation)%len(batch)+i)%len(batch)])
				}
			}
		}
	}
	return out, nil
}
