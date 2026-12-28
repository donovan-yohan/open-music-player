package mbexport

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"

	"github.com/lib/pq"
)

// Weight measures catalog evidence, not plays. A shared name is more likely
// to refer to the widely credited artist or the more frequently issued copy.
// Count official releases once, not every territory or track position.
// Each query returns one row per root, not per track placement or credit.
// Bound variable-length values in Postgres *before* the driver receives them.
// Select an extra item/character so the exporter can report capped rows.
const artistSQL = `
SELECT x.gid, left(x.name,2049), x.comment,
 ARRAY(SELECT DISTINCT left(v.name,2049) COLLATE "C"
       FROM musicbrainz.artist_alias a, LATERAL (VALUES (a.name),(a.sort_name)) v(name)
       WHERE a.artist=x.id AND v.name<>x.name ORDER BY 1 LIMIT 129),
 left(x.sort_name,2049),
 (SELECT count(*) FROM musicbrainz.artist_credit_name n WHERE n.artist=x.id)
FROM musicbrainz.artist x WHERE true`

const creditSQL = `
 left(ac.name,2049),
 (SELECT json_agg(c ORDER BY c.position) FROM (
    SELECT n.position, a.gid, left(n.name,2049) AS name, left(a.name,2049) AS canonical
    FROM musicbrainz.artist_credit_name n LEFT JOIN musicbrainz.artist a ON a.id=n.artist
    WHERE n.artist_credit=x.artist_credit ORDER BY n.position LIMIT 129
 ) c)`

// Compare partial dates with null parts last, like MusicBrainz. In particular,
// a recording on a later edition does not inherit the group's earliest date.
const datesSQL = `
 LEFT JOIN LATERAL (
   SELECT date_year, date_month, date_day FROM musicbrainz.release_country WHERE release=r.id
   UNION ALL
   SELECT date_year, date_month, date_day FROM musicbrainz.release_unknown_country WHERE release=r.id
 ) d ON r.status IS DISTINCT FROM 6 AND d.date_year IS NOT NULL`

const albumSQL = `
SELECT x.gid, left(x.name,2049), x.comment,
 ARRAY(SELECT left(v.name,2049) COLLATE "C" FROM (
         SELECT n.name FROM musicbrainz.release_group_alias a, LATERAL (VALUES (a.name),(a.sort_name)) n(name)
         WHERE a.release_group=x.id
         UNION ALL SELECT name FROM musicbrainz.release WHERE release_group=x.id
       ) v WHERE v.name<>x.name GROUP BY 1 ORDER BY 1 LIMIT 129),` + creditSQL + `,
 (SELECT array_to_json(min(ARRAY[d.date_year,d.date_month,d.date_day]))
  FROM musicbrainz.release r ` + datesSQL + ` WHERE r.release_group=x.id),
 (SELECT count(*) FROM musicbrainz.release WHERE release_group=x.id AND status=1)
FROM musicbrainz.release_group x LEFT JOIN musicbrainz.artist_credit ac ON ac.id=x.artist_credit
WHERE true`

const songSQL = `
SELECT x.gid, left(x.name,2049), x.comment,
 ARRAY(SELECT left(v.name,2049) COLLATE "C" FROM (
         SELECT n.name FROM musicbrainz.recording_alias a, LATERAL (VALUES (a.name),(a.sort_name)) n(name)
         WHERE a.recording=x.id
         UNION ALL SELECT name FROM musicbrainz.track WHERE recording=x.id AND NOT is_data_track
       ) v WHERE v.name<>x.name GROUP BY 1 ORDER BY 1 LIMIT 129),` + creditSQL + `,
 coalesce(x.length,0),
 (SELECT json_agg(g ORDER BY g.first, g.gid) FROM (
   SELECT rg.gid, left(rg.name,2049) AS name, min(ARRAY[d.date_year,d.date_month,d.date_day]) AS first,
          count(DISTINCT r.id) FILTER (WHERE r.status=1) AS editions
   FROM musicbrainz.track t
   JOIN musicbrainz.medium m ON m.id=t.medium
   JOIN musicbrainz.release r ON r.id=m.release
   JOIN musicbrainz.release_group rg ON rg.id=r.release_group ` + datesSQL + `
   WHERE t.recording=x.id AND NOT t.is_data_track
   GROUP BY rg.id ORDER BY first, rg.gid LIMIT 513
 ) g),
 ARRAY(SELECT DISTINCT left(u.url,2049) COLLATE "C"
       FROM musicbrainz.l_recording_url lu
       JOIN musicbrainz.url u ON u.id=lu.entity1
       JOIN musicbrainz.link l ON l.id=lu.link
       JOIN musicbrainz.link_type lt ON lt.id=l.link_type
       WHERE lu.entity0=x.id AND NOT l.ended AND l.attribute_count=0
         AND NOT EXISTS (SELECT 1 FROM musicbrainz.link_attribute la WHERE la.link=l.id)
         AND lt.entity_type0='recording' AND lt.entity_type1='url'
         AND lt.gid IN ('7e41ef12-a124-4324-afdb-fdbae687a89c','b5f3058a-666c-406f-aafb-f9249fc7b122')
         AND (u.url LIKE 'https://music.youtube.com/watch?%' OR u.url LIKE 'https://soundcloud.com/%')
       ORDER BY 1 LIMIT 33)
FROM musicbrainz.recording x LEFT JOIN musicbrainz.artist_credit ac ON ac.id=x.artist_credit
WHERE NOT x.video`

func scanSource(rows *sql.Rows, kind string) (source, error) {
	var s source
	var credits, dates []byte
	s.Kind = kind
	cols := []any{&s.MBID, &s.Title, &s.Version, pq.Array(&s.Aliases)}
	switch kind {
	case "artist":
		cols = append(cols, &s.SortName, &s.Weight)
	case "album":
		cols = append(cols, &s.Artist, &credits, &dates, &s.Weight)
	case "song":
		cols = append(cols, &s.Artist, &credits, &s.DurationMS, &dates, pq.Array(&s.SourceURLs))
	}
	if err := rows.Scan(cols...); err != nil {
		return s, err
	}
	if credits != nil {
		if err := json.Unmarshal(credits, &s.Members); err != nil {
			return s, err
		}
	}
	if dates == nil {
		return s, nil
	}
	if kind == "album" {
		if err := json.Unmarshal(dates, &s.First); err != nil {
			return s, err
		}
	} else if err := json.Unmarshal(dates, &s.Groups); err != nil {
		return s, err
	}
	return s, nil
}

// ProjectionError identifies an invalid public record without disclosing the
// source text, the database URL or a nested database driver diagnostic.
type ProjectionError struct {
	Kind string
	MBID string
	Err  error
}

func (e *ProjectionError) Error() string { return fmt.Sprintf("invalid %s %s", e.Kind, e.MBID) }
func (e *ProjectionError) Unwrap() error { return e.Err }

type projection struct{ kind, sql string }

var projections = [...]projection{{"artist", artistSQL}, {"album", albumSQL}, {"song", songSQL}}

func (p projection) write(ctx context.Context, tx *sql.Tx, ids []string, emit func(row, bool) error) error {
	var args []any
	var missing map[string]bool
	if ids != nil {
		p.sql += ` AND x.gid=ANY($1::uuid[])`
		args = append(args, pq.Array(ids))
		missing = make(map[string]bool, len(ids))
		for _, id := range ids {
			missing[id] = true
		}
	}
	// pq drains unread rows on Close. Cancel first on an early scan or
	// output failure instead of completing a multi-million-row snapshot.
	readCtx, cancel := context.WithCancel(ctx)
	result, err := tx.QueryContext(readCtx, p.sql+` ORDER BY x.id`, args...)
	if err != nil {
		cancel()
		return err
	}
	defer result.Close()
	defer cancel()
	for result.Next() {
		s, err := scanSource(result, p.kind)
		if err != nil {
			return err
		}
		r, limited, err := s.project()
		if err != nil {
			if validID(s.MBID) {
				return &ProjectionError{Kind: p.kind, MBID: s.MBID, Err: err}
			}
			return err
		}
		delete(missing, r.MBID)
		if err := emit(r, limited); err != nil {
			return err
		}
	}
	if err := result.Err(); err != nil {
		return err
	}
	for _, id := range ids {
		if missing[id] {
			if err := emit(row{Kind: p.kind, MBID: id, Deleted: true}, false); err != nil {
				return err
			}
		}
	}
	return nil
}
