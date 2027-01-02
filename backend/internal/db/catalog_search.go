package db

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/catalog"
)

// All catalog reads use the same binding. An MBID, a match or a shared track
// alone is insufficient: authorization names exact bytes and expires independently.
// $1 is always the authenticated account. e is the public catalog entry.
const exactGrant = ` FROM catalog_grants g LEFT JOIN tracks t ON t.id=g.track_id
 WHERE e.kind='song' AND g.recording_id=e.mbid AND g.ready_at IS NOT NULL AND g.revoked_at IS NULL AND g.expires_at>clock_timestamp()
 AND e.duration_ms>0 AND abs(e.duration_ms::bigint*g.sample_rate-g.frames::bigint*1000)<=LEAST(e.duration_ms/50,2000)*g.sample_rate::bigint
 AND (g.track_id IS NULL OR (t.private_owner_id IS NULL AND t.mb_verified AND t.mb_recording_id=g.recording_id
 AND t.storage_key=g.storage_key AND t.source_file_hash=g.source_file_hash AND t.file_size_bytes=g.file_size_bytes
 AND t.duration_ms>0 AND abs(t.duration_ms::bigint*g.sample_rate-g.frames::bigint*1000)<=LEAST(t.duration_ms/50,2000)*g.sample_rate::bigint))
 AND NOT EXISTS(SELECT 1 FROM catalog_source_rejections x WHERE x.user_id=$1 AND x.recording_id=e.mbid AND x.source_id=g.source_id)`

// A later catalog publication must not turn a private presentation into
// a general grant or let it survive an operator disconnect.
const activeGrant = exactGrant + ` AND NOT EXISTS(SELECT 1 FROM radio_media h WHERE h.source_id=g.source_id)`

const ownedCatalogTrack = ` FROM tracks t JOIN user_library l ON l.track_id=t.id AND l.user_id=$1
 WHERE e.kind='song' AND t.mb_recording_id=e.mbid AND t.mb_verified AND t.private_owner_id IS NULL`

const catalogAvailability = ` LEFT JOIN LATERAL (SELECT t.id ` + ownedCatalogTrack + ` ORDER BY t.id LIMIT 1) mine ON TRUE
 LEFT JOIN LATERAL (SELECT g.source_id,g.can_save,g.track_id ` + activeGrant + ` ORDER BY g.can_save DESC,g.source_id LIMIT 1) playable ON TRUE`

const catalogHitColumns = `e.record, COALESCE(mine.id,0), COALESCE(playable.source_id::text,''), mine.id IS NULL AND COALESCE(playable.can_save,false)`

func readHits(rows *sql.Rows) ([]catalog.Hit, error) {
	defer rows.Close()
	var hits []catalog.Hit
	for rows.Next() {
		var h catalog.Hit
		var data []byte
		if err := rows.Scan(&data, &h.Entry.TrackID, &h.Entry.SourceID, &h.Entry.CanSave); err != nil {
			return nil, err
		}
		if err := json.Unmarshal(data, &h.Record); err != nil {
			return nil, fmt.Errorf("read catalog metadata: %w", err)
		}
		h.Entry.Identity = h.Record.Identity
		hits = append(hits, h)
	}
	return hits, rows.Err()
}

func (r *CatalogRepository) read(ctx context.Context, fn func(*sql.Tx) error) (catalog.Revision, error) {
	tx, err := r.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true, Isolation: sql.LevelRepeatableRead})
	if err != nil {
		return catalog.Revision{}, err
	}
	defer tx.Rollback()
	publication, err := readPublication(ctx, tx)
	if err != nil {
		return catalog.Revision{}, err
	}
	if err = fn(tx); err != nil {
		return catalog.Revision{}, err
	}
	return publication.Revision, tx.Commit()
}

func (r *CatalogRepository) Search(ctx context.Context, user uuid.UUID, s catalog.Search, now time.Time) (catalog.Page, error) {
	query, err := s.Query()
	if err != nil || user == uuid.Nil {
		return catalog.Page{}, catalog.ErrInvalid
	}
	page := catalog.Page{Results: []catalog.Entry{}}
	revision, err := r.read(ctx, func(tx *sql.Tx) error {
		hits, err := r.catalogSearch(ctx, tx, user, s, now, query, nil)
		if err != nil {
			return err
		}
		if len(hits) == 0 {
			if near := query.NearTitles(); len(near) > 0 {
				hits, err = r.catalogSearch(ctx, tx, user, s, now, query, near)
				if err != nil {
					return err
				}
			}
		} else if query.Key != "" {
			catalog.Rank(hits, query.Key)
		}
		_, page.Match = catalog.Leading(hits, "", query.Key)
		lo := min(s.Offset, len(hits))
		hi := min(lo+s.Limit, len(hits))
		for _, hit := range hits[lo:hi] {
			page.Results = append(page.Results, hit.Entry)
		}
		page.HasMore = hi < len(hits) && hi <= catalog.MaxOffset
		return nil
	})
	if err != nil {
		return catalog.Page{}, err
	}
	page.Revision = revision
	return page, nil
}

// Owned maps recordings to this account's own verified copies, by the same
// rule that marks a published song as already in the Library.
func (r *CatalogRepository) Owned(ctx context.Context, user uuid.UUID, recordings []string) (map[string]int64, error) {
	owned := make(map[string]int64)
	if len(recordings) == 0 {
		return owned, nil
	}
	rows, err := r.db.QueryContext(ctx, `SELECT e.mbid,mine.id FROM (SELECT 'song' AS kind,unnest($2::uuid[]) AS mbid) e
 JOIN LATERAL (SELECT t.id `+ownedCatalogTrack+` ORDER BY t.id LIMIT 1) mine ON TRUE`, user, pq.Array(recordings))
	if err != nil {
		return nil, fmt.Errorf("find owned recordings: %w", err)
	}
	defer rows.Close()
	for rows.Next() {
		var mbid string
		var track int64
		if err := rows.Scan(&mbid, &track); err != nil {
			return nil, fmt.Errorf("find owned recordings: %w", err)
		}
		owned[mbid] = track
	}
	return owned, rows.Err()
}

// Broad prefixes can hit millions of rows. Read the high-weight part of
// the same (weight, kind, id) order first. A zero LIMIT skips the full GIN
// scan. Both tiers must apply every filter before spending the shared limit.
func catalogWords(q catalog.Phrase, filter string, bind func(any) string) string {
	condition := "terms @@ " + bind(q.Terms) + "::tsquery"
	if q.Anchor != "" {
		// Use long words to find candidates; recheck e.g. "the" and the last
		// initial on those rows rather than expanding the whole prefix index.
		condition = "terms @@ " + bind(q.Anchor) + "::tsquery AND (" + condition + ") IS TRUE"
	}
	base := `SELECT kind,mbid FROM catalog_entries WHERE ` + filter + ` AND ` + condition
	const order = ` ORDER BY weight DESC,kind,mbid LIMIT `
	// Keep the fixed outer bound visible to the planner: it otherwise assumes
	// the dynamic LIMIT will return 10% of all matches and can scan the whole
	// catalog just to hydrate these IDs.
	return `(WITH leaders AS MATERIALIZED (` + base + ` AND weight>=8` + order + `384)
	 SELECT * FROM leaders UNION ALL (` + base + ` AND weight<8` + order + `(SELECT 384-count(*) FROM leaders)) LIMIT 384)`
}

// Keep exact and title-prefix candidates independently of the word index. An
// artist with thousands of songs must not be crowded out by their own credits.
func (r *CatalogRepository) catalogSearch(ctx context.Context, tx *sql.Tx, user uuid.UUID, s catalog.Search, now time.Time, query catalog.Phrase, near []string) ([]catalog.Hit, error) {
	key := query.Key
	args := []any{user}
	bind := func(v any) string { args = append(args, v); return "$" + strconv.Itoa(len(args)) }
	filter := "TRUE"
	if s.Kind != "" && s.Kind != "all" {
		filter += " AND kind=" + bind(s.Kind)
	}
	if s.ArtistMBID != "" {
		filter += " AND artist_ids @> ARRAY[" + bind(s.ArtistMBID) + "::uuid] AND kind<>'artist'"
	}
	if s.AlbumMBID != "" {
		filter += " AND album_ids @> ARRAY[" + bind(s.AlbumMBID) + "::uuid] AND kind='song'"
	}
	if s.Releases {
		filter += " AND kind='album' AND released_on IS NOT NULL AND released_on<=" + bind(now.Format("2006-01-02")) + "::date"
	}
	order := "released_on DESC NULLS LAST,weight DESC,mbid,kind"
	if s.WidestFirst && key == "" {
		order = `weight DESC,record->>'releaseDate' DESC NULLS LAST,record->>'title' COLLATE "C",mbid,kind`
	}
	var selected string
	switch {
	case key == "":
		selected = `SELECT * FROM catalog_entries WHERE ` + filter + ` ORDER BY ` + order + ` LIMIT ` + bind(s.Offset+s.Limit+1)
	case len(near) > 0:
		matches := `title_key = ANY(` + bind(pq.Array(near)) + `::text[])`
		order = "(kind='artist') DESC,weight DESC,title_key,kind,mbid"
		if r.db.TrigramEnabled {
			// Bound missing-letter and substitution guesses to well-supported
			// titles of comparable length. Exact single edits still see all rows.
			val := bind(key)
			matches += ` OR (weight>=8 AND title_key % ` + val + ` AND abs(length(title_key)-length(` + val + `))<=1)`
			order = "similarity(title_key," + val + ") DESC," + order
		}
		selected = `SELECT * FROM catalog_entries WHERE ` + filter + ` AND (` + matches + `) ORDER BY ` + order + ` LIMIT ` + bind(s.Offset+s.Limit+1)
	default:
		val := bind(key)
		branches := []string{`(SELECT kind,mbid FROM catalog_entries WHERE ` + filter + ` AND title_key>=` + val + ` AND title_key<` + val + `||chr(1114111) ORDER BY title_key,weight DESC,kind,mbid LIMIT 256)`}
		// Use bytes here: two ideographs can already name a whole artist.
		if query.Terms != "" && (len(key) >= 3 || s.ArtistMBID != "" || s.AlbumMBID != "") {
			branches = append(branches, catalogWords(query, filter, bind))
		}
		selected = `SELECT e.* FROM (` + strings.Join(branches, " UNION ") + `) ids JOIN catalog_entries e USING(kind,mbid)`
	}
	rows, err := tx.QueryContext(ctx, `SELECT `+catalogHitColumns+` FROM (`+selected+`) e `+catalogAvailability+` ORDER BY `+order, args...)
	if err != nil {
		return nil, fmt.Errorf("query catalog: %w", err)
	}
	return readHits(rows)
}

func (r *CatalogRepository) Record(ctx context.Context, kind, mbid string) (catalog.Record, error) {
	if !catalog.ValidID(mbid) {
		return catalog.Record{}, catalog.ErrInvalid
	}
	var raw []byte
	var item catalog.Record
	err := r.db.QueryRowContext(ctx, `SELECT record FROM catalog_entries WHERE kind=$1 AND mbid=$2`, kind, mbid).Scan(&raw)
	if errors.Is(err, sql.ErrNoRows) {
		return item, catalog.ErrNotFound
	}
	if err != nil {
		return item, err
	}
	err = json.Unmarshal(raw, &item)
	return item, err
}
