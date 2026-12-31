package db

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"slices"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/weekly"
)

func (r *CatalogRepository) Recommend(ctx context.Context, user uuid.UUID, in catalog.Recommendation, algorithm string) (catalog.Page, error) {
	if user == uuid.Nil || !in.Valid() {
		return catalog.Page{}, catalog.ErrInvalid
	}
	page := catalog.Page{Results: []catalog.Entry{}}
	rev, err := r.read(ctx, func(tx *sql.Tx) error {
		seeds, err := catalogSeeds(ctx, tx, user, in)
		if err != nil {
			return err
		}
		profile, err := readListeningTaste(ctx, tx, user)
		if err != nil {
			return err
		}
		index := profile.Index()
		excluded, blocked, err := recommendationFilters(ctx, tx, user)
		if err != nil {
			return err
		}
		if len(seeds) == 0 && in.Mode == "playlist" && len(index.Artists) > 0 {
			// Only start from account taste for a blank playlist. An existing
			// playlist without verified recordings is not a request to change style.
			var empty bool
			if err = tx.QueryRowContext(ctx, `SELECT NOT EXISTS(SELECT 1 FROM playlist_tracks WHERE playlist_id=$1)`, in.PlaylistID).Scan(&empty); err != nil {
				return err
			}
			if empty {
				seeds, err = tasteSeeds(ctx, tx, index, excluded, blocked)
			}
		}
		if err != nil || len(seeds) == 0 {
			return err
		}
		if err = expandCatalogSeeds(ctx, tx, seeds, algorithm); err != nil {
			return err
		}
		hits, err := suggestionWindow(ctx, tx, user, in, seeds, excluded, blocked)
		if err != nil {
			return err
		}
		for i, h := range hits {
			hits[i].Preference = index.Affinity(h.Record.Artist, h.Record.Title)
		}
		results := catalog.Suggestions(seeds, hits)
		page.HasMore = len(results) > in.Limit
		page.Results = results[:min(in.Limit, len(results))]
		return nil
	})
	if err != nil {
		return catalog.Page{}, err
	}
	page.Revision = rev
	return page, nil
}

// Positions include both ends of a long playlist. The candidate filter below
// excludes the *whole* playlist, not only the eight sampled recordings.
func catalogSeeds(ctx context.Context, tx *sql.Tx, user uuid.UUID, in catalog.Recommendation) ([]catalog.Seed, error) {
	if in.Mode == "playlist" {
		var owned bool
		err := tx.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM playlists WHERE id=$1 AND user_id=$2 AND NOT is_public)`, in.PlaylistID, user).Scan(&owned)
		if err != nil {
			return nil, err
		}
		if !owned {
			return nil, catalog.ErrNotFound
		}
	}
	seeds, err := selectedCatalogSeeds(ctx, tx, user, in)
	if err == nil && in.Mode == "radio" && (len(seeds) == 0 || len(in.SeedTrackIDs) > len(seeds)) {
		return nil, catalog.ErrNotFound
	}
	return seeds, err
}

// A mixed playlist can contain both verified and private, unlinked recordings.
// Only its verified public identities may participate in catalog expansion.
func selectedCatalogSeeds(ctx context.Context, tx *sql.Tx, user uuid.UUID, in catalog.Recommendation) ([]catalog.Seed, error) {
	var rows *sql.Rows
	var err error
	if in.SeedMBID != "" {
		rows, err = tx.QueryContext(ctx, `SELECT 0,e.record,COALESCE(a.bpm,0),COALESCE(a.camelot,'') FROM catalog_entries e
  LEFT JOIN mb_acousticbrainz a ON a.recording_mbid=e.mbid WHERE e.kind='song' AND e.mbid=$1`, in.SeedMBID)
	} else {
		var input = `SELECT z.id,z.pos-1 AS pos FROM unnest($2::bigint[]) WITH ORDINALITY z(id,pos)`
		var arg any = pq.Array(in.SeedTrackIDs)
		if in.Mode == "playlist" {
			input = `SELECT track_id AS id,position AS pos FROM playlist_tracks WHERE playlist_id=$2`
			arg = in.PlaylistID
		}
		rows, err = tx.QueryContext(ctx, `WITH selected AS ( `+input+` ),
  ordered AS MATERIALIZED (
    SELECT t.id,s.pos,e.record,e.mbid,row_number() OVER(ORDER BY s.pos,t.id) AS n,count(*) OVER() AS total
    FROM selected s JOIN user_library l ON l.track_id=s.id AND l.user_id=$1 JOIN tracks t ON t.id=s.id
    JOIN catalog_entries e ON e.mbid=t.mb_recording_id AND e.kind='song'
    WHERE t.private_owner_id IS NULL AND t.mb_verified AND NOT t.metadata_user_edited
  ) SELECT o.pos,o.record,COALESCE(ta.effective_bpm,a.bpm,0),COALESCE(ta.effective_camelot,a.camelot,'') FROM ordered o
    LEFT JOIN mb_acousticbrainz a ON a.recording_mbid=o.mbid
    LEFT JOIN track_analysis ta ON ta.track_id=o.id AND ta.status='analyzed'
    WHERE o.total<=8 OR o.n IN(SELECT 1+((o.total-1)*k)/7 FROM generate_series(0,7)k)
    ORDER BY o.n`, user, arg)
	}
	if err != nil {
		return nil, fmt.Errorf("read catalog seeds: %w", err)
	}
	defer rows.Close()
	var seeds []catalog.Seed
	for rows.Next() {
		var seed catalog.Seed
		var raw []byte
		if err = rows.Scan(&seed.Position, &raw, &seed.BPM, &seed.Camelot); err != nil {
			return nil, err
		}
		if err = json.Unmarshal(raw, &seed.Record); err != nil {
			return nil, err
		}
		seeds = append(seeds, seed)
	}
	if err = rows.Err(); err != nil {
		return nil, err
	}
	return seeds, nil
}

// Only local public metadata participates. The optional cache never triggers
// a request for this listener's seed, and old or wrong-algorithm rows expire.
func expandCatalogSeeds(ctx context.Context, tx *sql.Tx, seeds []catalog.Seed, algorithm string) error {
	if err := expandRecordingNeighbors(ctx, tx, seeds); err != nil {
		return err
	}
	artists := []string{}
	for _, seed := range seeds {
		artists = append(artists, seed.ArtistMBIDs...)
	}
	if len(artists) == 0 {
		return nil
	}
	rows, err := tx.QueryContext(ctx, `SELECT e.mbid,COALESCE(e.record->'relatedMbids','[]'),COALESCE(s.payload,'[]')
 FROM catalog_entries e LEFT JOIN mb_listenbrainz_similar_artists s ON s.artist_mbid=e.mbid AND s.algorithm=$2
 AND s.retrieved_at BETWEEN NOW()-INTERVAL '30 days' AND NOW()
 WHERE e.kind='artist' AND e.mbid=ANY($1::uuid[])`, pq.Array(artists), algorithm)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var id string
		var direct, cached []byte
		if err = rows.Scan(&id, &direct, &cached); err != nil {
			return err
		}
		var other []string
		var related []ListenBrainzSimilarArtist
		if err = json.Unmarshal(direct, &other); err != nil {
			return err
		}
		if len(cached) <= 1<<20 && json.Unmarshal(cached, &related) == nil {
			for _, item := range related[:min(len(related), 20)] {
				if item.Score > 0 && item.ArtistMBID != uuid.Nil && (item.ReferenceMBID == uuid.Nil || item.ReferenceMBID.String() == id) {
					other = append(other, item.ArtistMBID.String())
				}
			}
		}
		for i, seed := range seeds {
			if slices.Contains(seed.ArtistMBIDs, id) {
				seeds[i].Neighbors = append(seeds[i].Neighbors, other...)
			}
		}
	}
	return rows.Err()
}

func recommendationFilters(ctx context.Context, tx *sql.Tx, user uuid.UUID) (excluded, blocked []string, err error) {
	// These are existing explicit feedback and block choices, not implicit
	// permission to read history or to send queries outside this server.
	excluded, blocked = []string{}, []string{}
	var raw []byte
	err = tx.QueryRowContext(ctx, `SELECT jsonb_build_object('Artists',state->'Artists','Feedback',state->'Feedback') FROM weekly_profiles WHERE user_id=$1`, user).Scan(&raw)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return nil, nil, err
	}
	if len(raw) > 0 {
		var state weekly.State
		if err = json.Unmarshal(raw, &state); err != nil {
			return nil, nil, err
		}
		for id, artist := range state.Artists {
			if artist.Blocked && catalog.ValidID(id) {
				blocked = append(blocked, id)
			}
		}
		for id, feedback := range state.Feedback {
			if feedback.Vote == "down" && catalog.ValidID(id) {
				excluded = append(excluded, id)
			}
		}
	}
	return excluded, blocked, nil
}

func suggestionWindow(ctx context.Context, tx *sql.Tx, user uuid.UUID, in catalog.Recommendation, seeds []catalog.Seed, excluded, blocked []string) ([]catalog.Suggestion, error) {
	excluded = append(excluded, in.ExcludeMBIDs...)
	recordings, artists, albums := []string{}, []string{}, []string{}
	tempos, keys := []float64{}, []string{}
	for _, seed := range seeds {
		if seed.MBID != "" {
			excluded = append(excluded, seed.MBID)
		}
		recordings = append(recordings, seed.RelatedMBIDs...)
		artists = append(artists, seed.ArtistMBIDs...)
		artists = append(artists, seed.Neighbors...)
		albums = append(albums, seed.Groups()...)
		if seed.BPM >= 30 && seed.BPM <= 300 && seed.Camelot != "" {
			tempos = append(tempos, seed.BPM)
			keys = append(keys, seed.Camelot)
		}
	}
	// Start from granted and owned IDs, not the entire world's recordings.
	// Admission precedes the window; negatives, stale grants and duplicates do
	// not consume the slots that should be available to an eligible result.
	rows, err := tx.QueryContext(ctx, `WITH pool AS MATERIALIZED (
  SELECT recording_id AS mbid FROM catalog_grants WHERE ready_at IS NOT NULL AND revoked_at IS NULL AND expires_at>now()
  UNION SELECT t.mb_recording_id FROM tracks t JOIN user_library l ON l.track_id=t.id
    WHERE $2::bigint>0 AND l.user_id=$1 AND t.private_owner_id IS NULL AND t.mb_verified AND t.mb_recording_id IS NOT NULL
 ), eligible AS (
  SELECT e.record,e.artist_ids,e.mbid,e.weight,mine.id,playable.source_id,playable.can_save,
    (e.mbid=ANY($5::uuid[])) AS direct,(e.artist_ids && $6::uuid[] OR e.album_ids && $7::uuid[]) AS related,
    EXISTS(SELECT 1 FROM unnest($8::float8[],$9::text[]) z(bpm,key)
      WHERE z.key ~ '^([1-9]|1[0-2])[AB]$' AND z.key=COALESCE(ta.effective_camelot,a.camelot)
        AND abs(COALESCE(ta.effective_bpm,a.bpm)-z.bpm)<=z.bpm*0.05) AS harmonic
  FROM pool JOIN catalog_entries e ON e.kind='song' AND e.mbid=pool.mbid `+catalogAvailability+`
  LEFT JOIN mb_acousticbrainz a ON a.recording_mbid=e.mbid
  LEFT JOIN track_analysis ta ON ta.track_id=mine.id AND ta.status='analyzed'
  WHERE NOT (e.mbid=ANY($3::uuid[])) AND NOT (e.artist_ids && $4::uuid[]) AND
  (($2=0 AND playable.source_id IS NOT NULL AND NOT EXISTS(
    SELECT 1 FROM user_library l JOIN tracks t ON t.id=l.track_id WHERE l.user_id=$1 AND t.mb_recording_id=e.mbid)) OR
   ($2>0 AND (mine.id IS NOT NULL OR playable.can_save) AND NOT EXISTS(
    SELECT 1 FROM playlist_tracks p JOIN tracks t ON t.id=p.track_id WHERE p.playlist_id=$2 AND t.mb_recording_id=e.mbid)))
 ) SELECT record,COALESCE(id,0),COALESCE(source_id::text,''),id IS NULL AND COALESCE(can_save,false),harmonic
   FROM eligible WHERE direct OR related OR harmonic
   ORDER BY direct DESC,row_number() OVER(PARTITION BY artist_ids[1] ORDER BY direct DESC,related DESC,weight DESC,mbid),related DESC,weight DESC,mbid LIMIT 512`,
		user, in.PlaylistID, pq.Array(excluded), pq.Array(blocked), pq.Array(recordings), pq.Array(artists), pq.Array(albums), pq.Array(tempos), pq.Array(keys))
	if err != nil {
		return nil, fmt.Errorf("read eligible catalog songs: %w", err)
	}
	defer rows.Close()
	var hits []catalog.Suggestion
	for rows.Next() {
		var h catalog.Suggestion
		var data []byte
		if err = rows.Scan(&data, &h.Entry.TrackID, &h.Entry.SourceID, &h.Entry.CanSave, &h.Harmonic); err != nil {
			return nil, err
		}
		if err = json.Unmarshal(data, &h.Record); err != nil {
			return nil, err
		}
		h.Entry.Identity = h.Record.Identity
		hits = append(hits, h)
	}
	return hits, rows.Err()
}
