package db

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/radio"
	"github.com/openmusicplayer/backend/internal/reccobeats"
)

// RadioCatalog is a read-only in-memory index, never a remote lookup.
type RadioCatalog interface {
	Lookup(recordingID, title, artist string, durationMs int) (reccobeats.Profile, bool)
}

func (r LibraryRepository) WithRadioCatalog(catalog RadioCatalog) *LibraryRepository {
	r.radioCatalog = catalog
	return &r
}

const (
	radioReadTimeout = 1500 * time.Millisecond
	// Bound the indexed membership prefix as well as the narrower eligible
	// feature window. Never hydrate a user's entire Library for radio.
	radioMembershipWindow = 1024
)

const radioEligibility = `t.duration_ms > 0 AND t.storage_key ~ '[^[:space:]]'`

// Keep the bounded membership prefix separate from the feature window. A
// refresh can explore a new subset without hydrating the whole Library.
func (r *LibraryRepository) ownedRadio(ctx context.Context, tx *sql.Tx, userID uuid.UUID, w radioWindow) ([]radio.Seed, []radio.Candidate, error) {
	request, seedIDs := w.request, w.seedIDs
	scope := request.Context()
	h := w.hints()
	// Owned selections already contribute their actual credits in the seeds CTE.
	if scope.SeedMBID != "" {
		seed := w.selected[0]
		h.addCredit(seed.Artist, len(seed.ArtistMBIDs) > 0)
	}
	const caseArgs = "$30, $31"
	rows, err := tx.QueryContext(ctx, `
		WITH seeds AS MATERIALIZED (
			SELECT input.position, t.id, `+radioTasteKey("t.artist", caseArgs)+` AS artist,
			       `+radioTasteKey("t.genre", caseArgs)+` AS genre,
			       CASE WHEN t.mb_verified THEN t.mb_artist_id END AS artist_id,
			       COALESCE(cardinality(link.artist_ids),0)>0 AS linked_artist,
			       CASE WHEN t.mb_verified THEN t.mb_recording_id END AS recording_id
			FROM unnest($2::bigint[]) WITH ORDINALITY AS input(id, position)
			JOIN user_library ul ON ul.user_id = $1 AND ul.track_id = input.id
			JOIN tracks t ON t.id = ul.track_id
			LEFT JOIN catalog_entries link ON $14 AND link.kind='song' AND link.mbid=t.mb_recording_id
				AND t.mb_verified AND t.private_owner_id IS NULL AND NOT t.metadata_user_edited
			WHERE (t.private_owner_id IS NULL OR t.private_owner_id = $1)
		), omitted AS MATERIALIZED (
			SELECT t.mb_recording_id FROM user_library l JOIN tracks t ON t.id=l.track_id
			WHERE $15 AND l.user_id=$1 AND l.track_id=ANY($3::bigint[])
			  AND (t.private_owner_id IS NULL OR t.private_owner_id=$1) AND t.mb_verified
		), pivot AS MATERIALIZED (
			-- Two descending index ranges wrap at the listener's oldest ID.
			-- Variation zero retains the original newest-first window.
			SELECT max(track_id) - $13::bigint % (max(track_id)-min(track_id)+1) AS id
			FROM user_library WHERE user_id=$1 AND $9
		), eligible AS NOT MATERIALIZED (
			SELECT ul.track_id, ul.xmin::text AS revision FROM user_library ul
			WHERE ul.user_id = $1 AND ul.track_id <> ALL($2::bigint[]) AND ul.track_id <> ALL($3::bigint[])
			  AND $9 AND (cardinality($2::bigint[])=0 OR EXISTS (SELECT 1 FROM seeds))
			  AND NOT EXISTS (SELECT 1 FROM playlist_tracks p WHERE p.playlist_id=$10 AND p.track_id=ul.track_id)
		), first_range AS MATERIALIZED (
			SELECT * FROM eligible WHERE track_id <= (SELECT id FROM pivot) ORDER BY track_id DESC LIMIT $4
		), membership AS MATERIALIZED (
			SELECT * FROM first_range
			UNION ALL
			(SELECT * FROM eligible WHERE $13>0 AND track_id > (SELECT id FROM pivot)
			 ORDER BY track_id DESC LIMIT $4-(SELECT count(*) FROM first_range))
		), candidates AS MATERIALIZED (
			SELECT t.id, m.revision FROM membership m JOIN tracks t ON t.id = m.track_id
			LEFT JOIN track_metadata_overrides o ON $15 AND o.user_id=$1 AND o.track_id=t.id
			LEFT JOIN catalog_entries link ON $14 AND link.kind='song' AND link.mbid=t.mb_recording_id
				AND t.mb_verified AND t.private_owner_id IS NULL AND NOT t.metadata_user_edited
			CROSS JOIN LATERAL (SELECT
				`+radioTasteKey("t.artist", caseArgs)+` AS artist,
				`+radioTasteKey("t.genre", caseArgs)+` AS genre,
				`+radioTasteKey("coalesce(o.artist,t.artist)", caseArgs)+` AS credit,
				`+radioTasteKey("coalesce(o.title,t.title)", caseArgs)+` AS title) k
			WHERE (t.private_owner_id IS NULL OR t.private_owner_id = $1) AND `+radioEligibility+`
			  AND (t.mb_recording_id IS NULL OR t.mb_recording_id <> ALL($11::uuid[]))
			  AND (t.mb_artist_id IS NULL OR t.mb_artist_id <> ALL($12::uuid[]))
			  AND NOT EXISTS (SELECT 1 FROM catalog_entries e WHERE e.kind='song' AND e.mbid=t.mb_recording_id AND e.artist_ids && $12::uuid[])
			  AND NOT EXISTS (SELECT 1 FROM playlist_tracks pt JOIN tracks p ON p.id=pt.track_id
			                  WHERE pt.playlist_id=$10 AND p.mb_recording_id=t.mb_recording_id)
			  AND NOT EXISTS (SELECT 1 FROM seeds s WHERE $15 AND s.recording_id=t.mb_recording_id)
			  AND NOT EXISTS (SELECT 1 FROM omitted o WHERE o.mb_recording_id=t.mb_recording_id)
			ORDER BY CASE
				WHEN NOT $15 THEN 0
				WHEN link.mbid=ANY($27::uuid[]) OR link.artist_ids && $28::uuid[] OR link.album_ids && $29::uuid[] THEN 0
				WHEN link.artist_ids && ARRAY(SELECT artist_id FROM seeds WHERE artist_id IS NOT NULL) THEN 0
				WHEN t.mb_verified AND (t.mb_artist_id=ANY($18::uuid[]) OR t.mb_artist_id IN (SELECT artist_id FROM seeds)) THEN 0
				WHEN k.artist<>ALL($20::text[]) AND
				     (k.artist=ANY($32::text[]) OR k.artist IN (SELECT artist FROM seeds WHERE artist_id IS NULL AND NOT linked_artist)
				      OR ((NOT t.mb_verified OR t.mb_artist_id IS NULL) AND COALESCE(cardinality(link.artist_ids),0)=0 AND
				          (k.artist=ANY($16::text[]) OR k.artist IN (SELECT artist FROM seeds)))) THEN 0
				WHEN k.genre<>ALL($21::text[]) AND
				     (k.genre=ANY($17::text[]) OR k.genre IN (SELECT genre FROM seeds)) THEN 1
				WHEN (k.credit=ANY($19::text[]) OR
				      link.mbid=ANY($25::uuid[]) OR link.artist_ids && $25::uuid[] OR link.album_ids && $25::uuid[]) AND
				     (k.credit,k.title)
				     NOT IN (SELECT * FROM unnest($23::text[], $24::text[])) THEN 2
				WHEN k.credit=ANY($22::text[]) OR
				     link.mbid=ANY($26::uuid[]) OR link.artist_ids && $26::uuid[] OR link.album_ids && $26::uuid[] THEN 3
				ELSE 4 END,
				CASE WHEN $13::bigint>0 THEN hashint8extended(t.id,$13) END, t.id DESC LIMIT $5
		), plays AS (
			SELECT track_id, COUNT(*) FILTER (WHERE NOT skipped) AS n,
			       COUNT(*) FILTER (WHERE skipped) AS skips FROM (
				SELECT track_id, skipped FROM play_events
				WHERE $7 AND user_id = $1 AND played_at <= now()
				ORDER BY played_at DESC, id DESC LIMIT 512
			) recent GROUP BY track_id
		), picked AS (
			SELECT position, id, ''::text AS revision FROM seeds
			UNION ALL
			SELECT 0, id, revision FROM candidates
		)
		SELECT p.position, t.id, COALESCE(tmo.title, t.title), COALESCE(tmo.artist, t.artist, ''),
		       COALESCE(tmo.album, t.album, ''), COALESCE(t.duration_ms, 0), COALESCE(t.storage_key, ''),
		       p.revision, t.xmin::text, COALESCE(t.artist, ''), CASE WHEN t.mb_verified THEN t.mb_artist_id END,
		       COALESCE(CASE WHEN ta.status = $6 THEN ta.effective_bpm
		                     WHEN $7 AND ta.overrides_json <> '{}'::jsonb THEN omp_effective_analysis_bpm('{}'::jsonb, ta.overrides_json) END, 0),
		       COALESCE(CASE WHEN ta.status = $6 THEN ta.effective_camelot
		                     WHEN $7 AND ta.overrides_json <> '{}'::jsonb THEN omp_effective_analysis_camelot('{}'::jsonb, ta.overrides_json) END, ''),
		       CASE WHEN $7 AND t.mb_verified AND t.private_owner_id IS NULL AND NOT t.metadata_user_edited
		            THEN t.mb_recording_id END, t.title,
		       f.track_id IS NOT NULL, COALESCE(plays.n, 0), COALESCE(plays.skips, 0),
		       $7 AND p.position = 0 AND EXISTS (
		           SELECT 1 FROM playlist_tracks pt JOIN playlists pl ON pl.id = pt.playlist_id
		           WHERE pt.track_id = t.id AND pl.user_id = $1
		       ),
		       CASE WHEN $8 THEN COALESCE(t.genre, '') ELSE '' END,
		       CASE WHEN $8 AND ta.status = $6 THEN
		           CASE WHEN jsonb_typeof(ta.summary_json#>'{energy,value}') = 'number'
		                THEN ta.summary_json#>'{energy,value}'
		                WHEN jsonb_typeof(ta.summary_json->'energy') = 'number'
		                THEN ta.summary_json->'energy' END
		       END, e.record, COALESCE(e.released_on BETWEEN CURRENT_DATE-90 AND CURRENT_DATE,false),
		       COALESCE(a.bpm,0), COALESCE(a.camelot,'')
		FROM picked p JOIN tracks t ON t.id = p.id
		LEFT JOIN catalog_entries e ON $14 AND e.kind='song' AND e.mbid=t.mb_recording_id
			AND t.mb_verified AND t.private_owner_id IS NULL AND NOT t.metadata_user_edited
		LEFT JOIN mb_acousticbrainz a ON a.recording_mbid=e.mbid
		LEFT JOIN track_favorites f ON $7 AND p.position = 0 AND f.user_id = $1 AND f.track_id = t.id
		LEFT JOIN plays ON p.position = 0 AND plays.track_id = t.id
		LEFT JOIN track_metadata_overrides tmo ON tmo.user_id = $1 AND tmo.track_id = t.id AND p.position = 0
		LEFT JOIN track_analysis ta ON ta.track_id = t.id
		ORDER BY (p.position = 0), p.position, t.id DESC`,
		userID, pq.Array(seedIDs), pq.Array(request.Exclusions()), radioMembershipWindow, radio.CandidateLimit, AnalysisStatusAnalyzed,
		request.Mode() != "", request.Mode() == radio.Mix || scope.Kind != "",
		scope.Sources != "catalog", scope.PlaylistID, pq.Array(w.excluded), pq.Array(w.blocked), scope.Variation, w.published,
		scope.Kind != "", pq.Array(h.credits), pq.Array(h.genres), pq.Array(h.artistIDs), pq.Array(h.library),
		pq.Array(radio.ArtistPlaceholders()), pq.Array(radio.GenrePlaceholders()), pq.Array(h.imports),
		pq.Array(h.loneArtists), pq.Array(h.loneTitles), pq.Array(h.libraryIDs), pq.Array(h.importIDs),
		pq.Array(h.direct), pq.Array(append(h.artistIDs, h.neighbors...)), pq.Array(h.albums), radioCaseFrom, radioCaseTo, pq.Array(h.unverified))
	if err != nil {
		return nil, nil, fmt.Errorf("read radio candidate window: %w", err)
	}
	defer rows.Close()
	seeds := make([]radio.Seed, 0, len(seedIDs))
	candidates := make([]radio.Candidate, 0, radio.CandidateLimit)
	for rows.Next() {
		var position int
		var c radio.Candidate
		var artistID, recordingID uuid.NullUUID
		var title string
		var energy, raw []byte
		var rec catalog.Record
		var bpm float64
		var key string
		if err := rows.Scan(&position, &c.ID, &c.Title, &c.Artist, &c.Album, &c.DurationMs, &c.StorageKey,
			&c.MembershipRevision, &c.SourceRevision, &c.Features.Artist, &artistID, &c.Features.BPM, &c.Features.Camelot,
			&recordingID, &title, &c.Features.Favorite, &c.Features.Plays, &c.Features.Skips, &c.Features.InPlaylist,
			&c.Features.Genre, &energy, &raw, &c.Features.RecentRelease, &bpm, &key); err != nil {
			return nil, nil, fmt.Errorf("scan radio candidate window: %w", err)
		}
		if value := decodeFiniteFloat(energy); value != nil && *value >= 0 && *value <= 1 {
			c.Features.LocalEnergy = value
		}
		if artistID.Valid {
			c.Features.VerifiedArtistID = artistID.UUID
		}
		if recordingID.Valid && scope.Kind != "" {
			c.RecordingMBID = recordingID.UUID.String()
		}
		if recordingID.Valid && r.radioCatalog != nil {
			if profile, ok := r.radioCatalog.Lookup(recordingID.UUID.String(), title, c.Features.Artist, c.DurationMs); ok {
				applyRadioProfile(&c.Features, profile)
			}
		}
		if len(raw) > 0 {
			if err := json.Unmarshal(raw, &rec); err != nil {
				return nil, nil, fmt.Errorf("read radio recording metadata: %w", err)
			}
			c.Features.AddRecordingArtists(rec.ArtistMBIDs)
			if c.Features.BPM == 0 {
				c.Features.BPM = bpm
			}
			if c.Features.Camelot == "" {
				c.Features.Camelot = key
			}
		}
		if position > 0 {
			seeds = append(seeds, radio.Seed{Position: position - 1, Features: c.Features})
		} else if c.StorageKey = strings.TrimSpace(c.StorageKey); c.StorageKey != "" {
			w.personalize(&c, rec)
			candidates = append(candidates, c)
		}
	}
	if err := rows.Err(); err != nil {
		return nil, nil, fmt.Errorf("read radio candidate rows: %w", err)
	}
	return seeds, candidates, nil
}

func applyRadioProfile(f *radio.Features, p reccobeats.Profile) {
	f.Vibe = &radio.Vibe{
		Energy: p.Energy, Valence: p.Valence, Danceability: p.Danceability,
		Acousticness: p.Acousticness, Instrumentalness: p.Instrumentalness,
	}
	if f.BPM == 0 {
		f.BPM = p.BPM
	}
	if f.Camelot == "" {
		f.Mode = p.Mode
	}
}

// CurrentRadioCandidates fences stored-object probes against a committed
// membership removal/re-add or source replacement. No DB transaction is held
// while waiting for storage. This is not a media lease; signing checks again.
func (r *LibraryRepository) CurrentRadioCandidates(ctx context.Context, userID uuid.UUID, checked []radio.Match) (map[int64]bool, error) {
	current := make(map[int64]bool, len(checked))
	if len(checked) == 0 {
		return current, nil
	}
	if len(checked) > radio.ProbeLimit || userID == uuid.Nil {
		return nil, radio.ErrInvalidRequest
	}
	ctx, cancel := context.WithTimeout(ctx, radioReadTimeout)
	defer cancel()
	ids := make([]int64, 0, len(checked))
	memberships := make([]string, 0, len(checked))
	sources := make([]string, 0, len(checked))
	for _, match := range checked {
		ids = append(ids, match.Candidate.ID)
		memberships = append(memberships, match.Candidate.MembershipRevision)
		sources = append(sources, match.Candidate.SourceRevision)
	}
	rows, err := r.db.QueryContext(ctx, `
		SELECT t.id
		FROM unnest($2::bigint[], $3::text[], $4::text[]) AS checked(id, membership, source)
		JOIN user_library ul ON ul.user_id = $1 AND ul.track_id = checked.id AND ul.xmin::text = checked.membership
		JOIN tracks t ON t.id = ul.track_id AND t.xmin::text = checked.source
		WHERE (t.private_owner_id IS NULL OR t.private_owner_id = $1) AND `+radioEligibility,
		userID, pq.Array(ids), pq.Array(memberships), pq.Array(sources))
	if err != nil {
		return nil, fmt.Errorf("recheck radio membership and source: %w", err)
	}
	defer rows.Close()
	for rows.Next() {
		var id int64
		if err := rows.Scan(&id); err != nil {
			return nil, fmt.Errorf("scan current radio candidate: %w", err)
		}
		current[id] = true
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("read current radio candidates: %w", err)
	}
	return current, nil
}
