package db

import (
	"context"
	"fmt"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/lib/pq"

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

// RadioCandidates reads ordered owned seeds and an eligible candidate window
// from one statement snapshot. The indexed prefix uses high track IDs first;
// it is an exploration budget, not a similarity score or result limit.
func (r *LibraryRepository) RadioCandidates(ctx context.Context, userID uuid.UUID, request radio.Request) ([]radio.Seed, []radio.Candidate, error) {
	if userID == uuid.Nil || request.Limit() == 0 {
		return nil, nil, radio.ErrInvalidRequest
	}
	ctx, cancel := context.WithTimeout(ctx, radioReadTimeout)
	defer cancel()
	seedIDs := request.Seeds()
	rows, err := r.db.QueryContext(ctx, `
		WITH seeds AS MATERIALIZED (
			SELECT input.position, t.id
			FROM unnest($2::bigint[]) WITH ORDINALITY AS input(id, position)
			JOIN user_library ul ON ul.user_id = $1 AND ul.track_id = input.id
			JOIN tracks t ON t.id = ul.track_id
			WHERE (t.private_owner_id IS NULL OR t.private_owner_id = $1)
		), membership AS MATERIALIZED (
			SELECT ul.track_id, ul.xmin::text AS revision FROM user_library ul
			WHERE ul.user_id = $1 AND ul.track_id <> ALL($2::bigint[]) AND ul.track_id <> ALL($3::bigint[])
			  AND EXISTS (SELECT 1 FROM seeds)
			ORDER BY ul.track_id DESC LIMIT $4
		), candidates AS MATERIALIZED (
			SELECT t.id, m.revision FROM membership m JOIN tracks t ON t.id = m.track_id
			WHERE (t.private_owner_id IS NULL OR t.private_owner_id = $1) AND `+radioEligibility+`
			ORDER BY t.id DESC LIMIT $5
		), plays AS (
			SELECT track_id, COUNT(*) FILTER (WHERE NOT skipped) AS n,
			       COUNT(*) FILTER (WHERE skipped) AS skips FROM (
				SELECT track_id, skipped FROM play_events
				WHERE $8 AND user_id = $1 AND played_at <= now()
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
		                     WHEN $9 AND ta.overrides_json <> '{}'::jsonb THEN omp_effective_analysis_bpm('{}'::jsonb, ta.overrides_json) END, 0),
		       COALESCE(CASE WHEN ta.status = $6 THEN ta.effective_camelot
		                     WHEN $9 AND ta.overrides_json <> '{}'::jsonb THEN omp_effective_analysis_camelot('{}'::jsonb, ta.overrides_json) END, ''),
		       CASE WHEN $7 AND t.mb_verified AND t.private_owner_id IS NULL AND NOT t.metadata_user_edited
		            THEN t.mb_recording_id END, t.title,
		       f.track_id IS NOT NULL, COALESCE(plays.n, 0), COALESCE(plays.skips, 0),
		       $8 AND p.position = 0 AND EXISTS (
		           SELECT 1 FROM playlist_tracks pt JOIN playlists pl ON pl.id = pt.playlist_id
		           WHERE pt.track_id = t.id AND pl.user_id = $1
		       ),
		       CASE WHEN $10 THEN COALESCE(t.genre, '') ELSE '' END,
		       CASE WHEN $10 AND ta.status = $6 THEN
		           CASE WHEN jsonb_typeof(ta.summary_json#>'{energy,value}') = 'number'
		                THEN ta.summary_json#>'{energy,value}'
		                WHEN jsonb_typeof(ta.summary_json->'energy') = 'number'
		                THEN ta.summary_json->'energy' END
		       END
		FROM picked p JOIN tracks t ON t.id = p.id
		LEFT JOIN track_favorites f ON $8 AND p.position = 0 AND f.user_id = $1 AND f.track_id = t.id
		LEFT JOIN plays ON p.position = 0 AND plays.track_id = t.id
		LEFT JOIN track_metadata_overrides tmo ON tmo.user_id = $1 AND tmo.track_id = t.id AND p.position = 0
		LEFT JOIN track_analysis ta ON ta.track_id = t.id
		ORDER BY (p.position = 0), p.position, t.id DESC`,
		userID, pq.Array(seedIDs), pq.Array(request.Exclusions()), radioMembershipWindow, radio.CandidateLimit, AnalysisStatusAnalyzed,
		r.radioCatalog != nil && request.Mode() != "", request.Mode() == radio.Playlist, request.Mode() != "", request.Mode() == radio.Mix)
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
		var energy []byte
		if err := rows.Scan(&position, &c.ID, &c.Title, &c.Artist, &c.Album, &c.DurationMs, &c.StorageKey,
			&c.MembershipRevision, &c.SourceRevision, &c.Features.Artist, &artistID, &c.Features.BPM, &c.Features.Camelot,
			&recordingID, &title, &c.Features.Favorite, &c.Features.Plays, &c.Features.Skips, &c.Features.InPlaylist,
			&c.Features.Genre, &energy); err != nil {
			return nil, nil, fmt.Errorf("scan radio candidate window: %w", err)
		}
		if value := decodeFiniteFloat(energy); value != nil && *value >= 0 && *value <= 1 {
			c.Features.LocalEnergy = value
		}
		if artistID.Valid {
			c.Features.VerifiedArtistID = artistID.UUID
		}
		if recordingID.Valid {
			if profile, ok := r.radioCatalog.Lookup(recordingID.UUID.String(), title, c.Features.Artist, c.DurationMs); ok {
				applyRadioProfile(&c.Features, profile)
			}
		}
		if position > 0 {
			seeds = append(seeds, radio.Seed{Position: position - 1, Features: c.Features})
		} else if c.StorageKey = strings.TrimSpace(c.StorageKey); c.StorageKey != "" {
			candidates = append(candidates, c)
		}
	}
	if err := rows.Err(); err != nil {
		return nil, nil, fmt.Errorf("read radio candidate rows: %w", err)
	}
	if request.Mode() == radio.Playlist && len(candidates) > 0 {
		profile, err := readTaste(ctx, r.db, userID)
		if err != nil {
			return nil, nil, fmt.Errorf("read radio preferences: %w", err)
		}
		index := profile.Index()
		for i := range candidates {
			c := &candidates[i]
			c.Features.Preference = index.Affinity(c.Features.Artist, c.Title)
		}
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
