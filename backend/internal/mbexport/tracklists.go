package mbexport

import (
	"cmp"
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"math"
	"slices"
	"strings"

	"github.com/lib/pq"
)

// The tracklist feed is separate from the catalog feed: a published catalog
// has no place for editions, and its importer refuses fields it doesn't know.
// Rows keep the names of a MusicBrainz web service reply, so the reader checks
// and shows a stored edition exactly as it does a live one.
type tracklistLine struct {
	Group   *groupRow   `json:"group,omitempty"`
	Release *releaseRow `json:"release,omitempty"`
	Merged  []string    `json:"merged,omitempty"` // a retired ID, then the one that replaced it
}

type groupRow struct {
	ID           string        `json:"id"`
	Title        string        `json:"title"`
	PrimaryType  string        `json:"primary-type,omitempty"`
	FirstRelease string        `json:"first-release-date,omitempty"`
	ArtistCredit []creditName  `json:"artist-credit"`
	Releases     []*editionRow `json:"releases"`

	id, credit int64
	first      partial
}

// A missing artist credit is the same as the one above it: the edition's for
// a track, the group's for an edition.
type editionRow struct {
	ID             string       `json:"id"`
	Title          string       `json:"title"`
	ArtistCredit   []creditName `json:"artist-credit,omitempty"`
	Date           string       `json:"date,omitempty"`
	Country        string       `json:"country,omitempty"`
	Status         string       `json:"status,omitempty"`
	Disambiguation string       `json:"disambiguation,omitempty"`
	Media          []mediumRow  `json:"media"`

	group         *groupRow
	credit        int64
	cancelled     bool
	barcode       sql.NullString
	shown, sorted event
	discs         []disc
}

type mediumRow struct {
	Position   int    `json:"position"`
	Format     string `json:"format,omitempty"`
	TrackCount int    `json:"track-count"` // audio only, as MusicBrainz counts
}

// releaseRow has one disc for each of the edition's media, in the same order.
type releaseRow struct {
	ID    string `json:"id"`
	Group string `json:"release-group"`
	Media []disc `json:"media"`
}

type disc struct {
	Pregap     *trackRow  `json:"pregap,omitempty"`
	Tracks     []trackRow `json:"tracks,omitempty"`
	DataTracks []trackRow `json:"data-tracks,omitempty"`
}

type trackRow struct {
	ID           string       `json:"id"`
	Position     int          `json:"position"`
	Number       string       `json:"number"`
	Title        string       `json:"title"`
	Length       *int         `json:"length,omitempty"`
	ArtistCredit []creditName `json:"artist-credit,omitempty"`
	Recording    gid          `json:"recording"`

	credit int64
}

type gid struct {
	ID string `json:"id"`
}

type creditName struct {
	Name       string `json:"name"`
	JoinPhrase string `json:"joinphrase,omitempty"`
	Artist     struct {
		gid
		Name string `json:"name"`
	} `json:"artist"`
}

const (
	maxTracklistLine = 16 << 20 // a box set can have thousands of tracks, each with its own credit
	groupsPerPage    = 2000
)

// ExportTracklists writes every release group with its editions, every edition
// with its tracks in order, and every ID MusicBrainz has merged into another.
func ExportTracklists(ctx context.Context, db *sql.DB, dst io.Writer) (Stats, error) {
	tx, h, err := openReplica(ctx, db, "soundq-tracklists-v1")
	if err != nil {
		return Stats{}, err
	}
	defer tx.Rollback()
	// Every read below is a small list of IDs. PostgreSQL expects many more rows
	// than there are and would rather scan all recordings for each page.
	if _, err := tx.ExecContext(ctx, `SET LOCAL enable_seqscan=off; SET LOCAL enable_hashjoin=off; SET LOCAL enable_mergejoin=off`); err != nil {
		return Stats{}, fmt.Errorf("plan keyed reads: %w", err)
	}
	out, err := newStream(dst, h, maxTracklistLine)
	if err != nil {
		return Stats{}, err
	}
	countries, err := readCountries(ctx, tx)
	if err != nil {
		return Stats{}, fmt.Errorf("read countries: %w", err)
	}
	for last := int64(math.MinInt32); ; {
		groups, err := readEditions(ctx, tx, countries, last)
		if err != nil {
			return Stats{}, fmt.Errorf("read editions: %w", err)
		}
		if len(groups) == 0 {
			break
		}
		last = groups[len(groups)-1].id
		for _, g := range groups {
			if err := out.emit(tracklistLine{Group: g}); err != nil {
				return Stats{}, err
			}
			for _, r := range g.Releases {
				if err := out.emit(tracklistLine{Release: &releaseRow{ID: r.ID, Group: g.ID, Media: r.discs}}); err != nil {
					return Stats{}, err
				}
			}
		}
	}
	if out.count == 0 {
		return Stats{}, errors.New("empty snapshot")
	}
	for _, table := range []string{"release_group", "release"} {
		err := each(ctx, tx, `SELECT o.gid,n.gid FROM musicbrainz.`+table+`_gid_redirect o
 JOIN musicbrainz.`+table+` n ON n.id=o.new_id ORDER BY o.gid`, nil, func(scan scanFunc) error {
			ids := make([]string, 2)
			if err := scan(&ids[0], &ids[1]); err != nil {
				return err
			}
			return out.emit(tracklistLine{Merged: ids})
		})
		if err != nil {
			return Stats{}, fmt.Errorf("read merged %s: %w", table, err)
		}
	}
	if err := tx.Commit(); err != nil {
		return Stats{}, fmt.Errorf("end replica read: %w", err)
	}
	if err := out.end(); err != nil {
		return Stats{}, err
	}
	return Stats{Sequence: h.Sequence, Count: out.count}, nil
}

type scanFunc = func(...any) error

// each cancels a read that ends early. Closing alone makes pq read the rest.
func each(ctx context.Context, tx *sql.Tx, query string, args []any, row func(scanFunc) error) error {
	ctx, cancel := context.WithCancel(ctx)
	rows, err := tx.QueryContext(ctx, query, args...)
	if err != nil {
		cancel()
		return err
	}
	defer rows.Close()
	defer cancel()
	for rows.Next() {
		if err := row(rows.Scan); err != nil {
			return err
		}
	}
	return rows.Err()
}

// readEditions reads one page of release groups and everything under them.
func readEditions(ctx context.Context, tx *sql.Tx, countries map[int64]country, last int64) ([]*groupRow, error) {
	var groups []*groupRow
	byGroup, byRelease, byCredit := map[int64]*groupRow{}, map[int64]*editionRow{}, map[int64][]creditName{}
	var groupIDs, releaseIDs, mediumIDs, creditIDs []int64
	uses := func(credit int64) {
		if _, ok := byCredit[credit]; !ok {
			byCredit[credit] = nil
			creditIDs = append(creditIDs, credit)
		}
	}
	err := each(ctx, tx, `SELECT g.id,g.gid,g.name,g.artist_credit,coalesce(t.name,'') FROM musicbrainz.release_group g
 LEFT JOIN musicbrainz.release_group_primary_type t ON t.id=g.type WHERE g.id>$1 ORDER BY g.id LIMIT $2`, []any{last, groupsPerPage}, func(scan scanFunc) error {
		g := &groupRow{Releases: []*editionRow{}}
		if err := scan(&g.id, &g.ID, &g.Title, &g.credit, &g.PrimaryType); err != nil {
			return err
		}
		g.Title = titled(g.Title)
		uses(g.credit)
		groups, groupIDs, byGroup[g.id] = append(groups, g), append(groupIDs, g.id), g
		return nil
	})
	if err != nil || len(groups) == 0 {
		return nil, err
	}

	err = each(ctx, tx, `SELECT r.id,r.release_group,r.gid,r.name,r.artist_credit,coalesce(s.name,''),coalesce(r.status=6,false),r.barcode,r.comment
 FROM musicbrainz.release r LEFT JOIN musicbrainz.release_status s ON s.id=r.status
 WHERE r.release_group=ANY($1) ORDER BY r.id`, []any{pq.Array(groupIDs)}, func(scan scanFunc) error {
		r := &editionRow{Media: []mediumRow{}, discs: []disc{}, shown: undated, sorted: undated}
		var id, group int64
		if err := scan(&id, &group, &r.ID, &r.Title, &r.credit, &r.Status, &r.cancelled, &r.barcode, &r.Disambiguation); err != nil {
			return err
		}
		r.Title, r.group = titled(r.Title), byGroup[group]
		uses(r.credit)
		r.group.Releases = append(r.group.Releases, r)
		releaseIDs, byRelease[id] = append(releaseIDs, id), r
		return nil
	})
	if err != nil {
		return nil, err
	}

	err = each(ctx, tx, `SELECT release,country,date_year,date_month,date_day FROM musicbrainz.release_country WHERE release=ANY($1)
 UNION ALL SELECT release,NULL,date_year,date_month,date_day FROM musicbrainz.release_unknown_country WHERE release=ANY($1)`,
		[]any{pq.Array(releaseIDs)}, func(scan scanFunc) error {
			var release int64
			var area sql.NullInt64
			e := undated
			if err := scan(&release, &area, &e.date[0], &e.date[1], &e.date[2]); err != nil {
				return err
			}
			if c, ok := countries[area.Int64]; area.Valid && ok {
				e.country = c
			}
			r := byRelease[release]
			if cmp.Or(e.date.compare(r.shown.date), cmp.Compare(e.reading, r.shown.reading)) < 0 {
				r.shown = e
			}
			if cmp.Or(e.date.compare(r.sorted.date), cmp.Compare(e.bytes, r.sorted.bytes)) < 0 {
				r.sorted = e
			}
			if !r.cancelled && e.date.compare(r.group.first) < 0 {
				r.group.first = e.date
			}
			return nil
		})
	if err != nil {
		return nil, err
	}

	type slot struct {
		release *editionRow
		at      int
	}
	slots := map[int64]slot{}
	err = each(ctx, tx, `SELECT m.id,m.release,m.position,coalesce(f.name,'') FROM musicbrainz.medium m
 LEFT JOIN musicbrainz.medium_format f ON f.id=m.format WHERE m.release=ANY($1) ORDER BY m.release,m.position,m.id`,
		[]any{pq.Array(releaseIDs)}, func(scan scanFunc) error {
			var id, release int64
			var m mediumRow
			if err := scan(&id, &release, &m.Position, &m.Format); err != nil {
				return err
			}
			r := byRelease[release]
			slots[id] = slot{r, len(r.Media)}
			r.Media, r.discs = append(r.Media, m), append(r.discs, disc{})
			mediumIDs = append(mediumIDs, id)
			return nil
		})
	if err != nil {
		return nil, err
	}

	err = each(ctx, tx, `SELECT t.medium,t.gid,t.position,t.number,t.name,r.name,t.length,t.is_data_track,t.artist_credit,r.gid
 FROM musicbrainz.track t JOIN musicbrainz.recording r ON r.id=t.recording
 WHERE t.medium=ANY($1) ORDER BY t.medium,t.position,t.id`, []any{pq.Array(mediumIDs)}, func(scan scanFunc) error {
		var medium int64
		var t trackRow
		var recording string
		var data bool
		if err := scan(&medium, &t.ID, &t.Position, &t.Number, &t.Title, &recording, &t.Length, &data, &t.credit, &t.Recording.ID); err != nil {
			return err
		}
		if strings.TrimSpace(t.Title) == "" {
			t.Title = titled(recording)
		}
		uses(t.credit)
		at := slots[medium]
		d := &at.release.discs[at.at]
		switch {
		case t.Position == 0:
			d.Pregap = &t
		case data:
			d.DataTracks = append(d.DataTracks, t)
		default:
			d.Tracks = append(d.Tracks, t)
			at.release.Media[at.at].TrackCount++
		}
		return nil
	})
	if err != nil {
		return nil, err
	}

	err = each(ctx, tx, `SELECT n.artist_credit,n.name,n.join_phrase,a.gid,a.name FROM musicbrainz.artist_credit_name n
 JOIN musicbrainz.artist a ON a.id=n.artist WHERE n.artist_credit=ANY($1) ORDER BY n.artist_credit,n.position`,
		[]any{pq.Array(creditIDs)}, func(scan scanFunc) error {
			var id int64
			var c creditName
			err := scan(&id, &c.Name, &c.JoinPhrase, &c.Artist.ID, &c.Artist.Name)
			byCredit[id] = append(byCredit[id], c)
			return err
		})
	if err != nil {
		return nil, err
	}
	for _, g := range groups {
		if err := g.finish(byCredit); err != nil {
			return nil, err
		}
	}
	return groups, nil
}

// finish puts the editions in the order MusicBrainz lists them and names each
// credit that differs from the one above it.
func (g *groupRow) finish(credits map[int64][]creditName) error {
	missing := func(kind, id string) error {
		return &ProjectionError{Kind: kind, MBID: id, Err: errors.New("missing artist credit")}
	}
	if g.ArtistCredit = credits[g.credit]; g.ArtistCredit == nil {
		return missing("release group", g.ID)
	}
	g.FirstRelease = g.first.String()
	slices.SortStableFunc(g.Releases, func(a, b *editionRow) int {
		absent := func(r *editionRow) int {
			if r.barcode.Valid {
				return 0
			}
			return 1
		}
		return cmp.Or(a.sorted.date.compare(b.sorted.date), cmp.Compare(a.sorted.bytes, b.sorted.bytes),
			cmp.Compare(absent(a), absent(b)), cmp.Compare(a.barcode.String, b.barcode.String))
	})
	for _, r := range g.Releases {
		r.Date, r.Country = r.shown.date.String(), r.shown.code
		if r.credit != g.credit {
			if r.ArtistCredit = credits[r.credit]; r.ArtistCredit == nil {
				return missing("release", r.ID)
			}
		}
		for i := range r.discs {
			d := &r.discs[i]
			tracks := make([]*trackRow, 0, len(d.Tracks)+len(d.DataTracks)+1)
			if d.Pregap != nil {
				tracks = append(tracks, d.Pregap)
			}
			for j := range d.Tracks {
				tracks = append(tracks, &d.Tracks[j])
			}
			for j := range d.DataTracks {
				tracks = append(tracks, &d.DataTracks[j])
			}
			for _, t := range tracks {
				if t.credit == r.credit {
					continue
				}
				if t.ArtistCredit = credits[t.credit]; t.ArtistCredit == nil {
					return missing("track", t.ID)
				}
			}
		}
	}
	return nil
}

// A name of nothing but spaces is legal in MusicBrainz.
func titled(name string) string {
	if strings.TrimSpace(name) == "" {
		return "[untitled]"
	}
	return name
}

// An edition out in several countries on one day shows the first of them as
// people sort names. Editions themselves are listed in plain byte order.
type country struct {
	code           string
	reading, bytes int
}

func readCountries(ctx context.Context, tx *sql.Tx) (map[int64]country, error) {
	countries := make(map[int64]country)
	err := each(ctx, tx, `SELECT a.id,coalesce((SELECT min(code) FROM musicbrainz.iso_3166_1 WHERE area=a.id),''),
 row_number() OVER (ORDER BY a.name COLLATE "und-x-icu",a.id),row_number() OVER (ORDER BY a.name COLLATE "C",a.id)
 FROM musicbrainz.area a JOIN musicbrainz.country_area c ON c.area=a.id`, nil, func(scan scanFunc) error {
		var id int64
		var c country
		err := scan(&id, &c.code, &c.reading, &c.bytes)
		countries[id] = c
		return err
	})
	return countries, err
}

// event is when and where an edition came out.
type event struct {
	date partial
	country
}

var undated = event{country: country{reading: math.MaxInt, bytes: math.MaxInt}}

// partial is a date. Any part of it can be unknown.
type partial [3]*int

// compare puts an unknown part last.
func (d partial) compare(o partial) int {
	for i := range d {
		switch {
		case d[i] == nil && o[i] == nil:
		case d[i] == nil:
			return 1
		case o[i] == nil:
			return -1
		case *d[i] != *o[i]:
			return cmp.Compare(*d[i], *o[i])
		}
	}
	return 0
}

// String writes the date as the MusicBrainz web service does.
func (d partial) String() string {
	part := func(i int) bool { return d[i] != nil && *d[i] != 0 }
	if d[0] == nil && !part(1) && !part(2) {
		return ""
	}
	s := "????"
	if d[0] != nil {
		s = fmt.Sprintf("%04d", *d[0])
	}
	if part(1) {
		s += fmt.Sprintf("-%02d", *d[1])
	} else if part(2) {
		s += "-??"
	}
	if part(2) {
		s += fmt.Sprintf("-%02d", *d[2])
	}
	return s
}
