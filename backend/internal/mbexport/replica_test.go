package mbexport

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/openmusicplayer/backend/internal/testutil/pgfixture"
)

const albumID = "20000000-0000-4000-8000-000000000002"
const liveID = "30000000-0000-4000-8000-000000000002"
const standaloneID = "30000000-0000-4000-8000-000000000003"

func replica(t *testing.T) (context.Context, *sql.DB) {
	t.Helper()
	dsn := os.Getenv("OMP_POSTGRES_TEST_DSN")
	if dsn == "" {
		t.Skip("requires an explicit disposable loopback OMP_POSTGRES_TEST_DSN with CREATEDB")
	}
	database := pgfixture.NewMigratedDatabase(t, dsn)
	ctx, cancel := context.WithTimeout(t.Context(), 45*time.Second)
	t.Cleanup(cancel)
	if err := database.CheckDatabaseNotProtected(ctx); err != nil {
		t.Fatal(err)
	}
	execute(t, ctx, database.DB, readSQL(t, "testdata/replica.sql"))
	return ctx, database.DB
}

func readSQL(t *testing.T, path string) string {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func execute(t *testing.T, ctx context.Context, db *sql.DB, query string) {
	t.Helper()
	if _, err := db.ExecContext(ctx, query); err != nil {
		t.Fatal(err)
	}
}

func decode(t *testing.T, data []byte) (header, map[string]row) {
	t.Helper()
	lines := bytes.Split(data, []byte("\n"))
	if len(lines) < 3 || len(lines[len(lines)-1]) != 0 {
		t.Fatal("missing frame or terminal LF")
	}
	var h header
	if err := json.Unmarshal(lines[0], &h); err != nil {
		t.Fatal(err)
	}
	var end footer
	if err := json.Unmarshal(lines[len(lines)-2], &end); err != nil {
		t.Fatal(err)
	}
	prefix := data[:len(data)-len(lines[len(lines)-2])-1]
	if !end.End || end.Count != int64(len(lines)-3) || end.SHA256 != fmt.Sprintf("%x", sha256.Sum256(prefix)) {
		t.Fatalf("bad footer %+v", end)
	}
	rows := map[string]row{}
	for _, line := range lines[1 : len(lines)-2] {
		var r row
		if err := json.Unmarshal(line, &r); err != nil {
			t.Fatal(err)
		}
		if _, ok := rows[r.MBID]; ok || r.MBID == "" || r.Kind == "" || len(line) >= 1<<20 {
			t.Fatalf("bad key or row length: %q", r.MBID)
		}
		rows[r.MBID] = r
	}
	return h, rows
}

func batch(t *testing.T, ctx context.Context, db *sql.DB, from int64) (header, map[string]row) {
	t.Helper()
	var buf bytes.Buffer
	stats, err := Export(ctx, db, &buf, from)
	if err != nil {
		t.Fatal(err)
	}
	h, rows := decode(t, buf.Bytes())
	if stats.Count != int64(len(rows)) || stats.Sequence != h.Sequence {
		t.Fatalf("bad export stats: %+v", stats)
	}
	return h, rows
}

func TestSnapshot(t *testing.T) {
	ctx, db := replica(t)
	h, rows := batch(t, ctx, db, 0)
	if h.Format != "soundq-catalog-v1" || h.Kind != "snapshot" || h.Schema != 31 || h.From != 0 || h.Sequence != 40 || h.AsOf.Format(time.RFC3339) != "2024-05-20T08:00:00Z" || len(rows) != 8 {
		t.Fatalf("unexpected snapshot header or count: %+v, %d", h, len(rows))
	}
	a, g, s := rows[artistID], rows[groupID], rows[songID]
	if a.Kind != "artist" || a.Title != "Áster" || a.Version != "duo" || !slices.Contains(a.Aliases, "アスター") || !slices.Contains(a.Aliases, "Aster") {
		t.Errorf("artist: %+v", a)
	}
	if g.Kind != "album" || !slices.Contains(g.Aliases, "Printemps") || !slices.Contains(g.Aliases, "Spring deluxe") || g.ReleaseDate != "2022-02-28" || g.Artist != "Á. + Birch" || rows[albumID].ReleaseDate != "2027-09" {
		t.Errorf("groups: %+v %+v", g, rows[albumID])
	}
	if s.Kind != "song" || s.Version != "studio" || s.Title != "Bloom" || s.Artist != "Á. + Birch" || s.DurationMS != 200000 || !slices.Equal(s.ArtistMBIDs, []string{artistID, "10000000-0000-4000-8000-000000000002"}) || !slices.Equal(s.Credits, []string{"Á.", "Birch", "Áster"}) || !slices.Contains(s.Aliases, "Floraison") || !slices.Contains(s.Aliases, "Bloom (alt title)") || s.Album != "Spring" || s.AlbumMBID != groupID || !slices.Equal(s.AlbumMBIDs, []string{groupID, albumID}) || s.ReleaseDate != "2022-02-28" || !slices.Equal(s.SourceURLs, []string{"https://music.youtube.com/watch?v=abcDEF123_-", "https://soundcloud.com/example/bloom"}) {
		t.Errorf("recording: %+v", s)
	}
	if live := rows[liveID]; live.Title != s.Title || live.Version != "live in 2020" || live.ReleaseDate != "2027-09" || !slices.Equal(live.AlbumMBIDs, []string{albumID}) || len(live.SourceURLs) != 0 {
		t.Errorf("live: %+v", live)
	}
	if standalone := rows[standaloneID]; standalone.Title != "Standalone" || standalone.DurationMS != 0 || standalone.ReleaseDate != "" || len(standalone.AlbumMBIDs) != 0 {
		t.Errorf("standalone: %+v", standalone)
	}
}

func TestRankingDependencies(t *testing.T) {
	ctx, db := replica(t)
	execute(t, ctx, db, readSQL(t, "journal.sql"))
	_, before := batch(t, ctx, db, 0)
	// A second country on an edition is not a second edition. A cancelled
	// release is not evidence for ranking, nor is a data track.
	const other = "10000000-0000-4000-8000-000000000002"
	if before[groupID].Weight != 2 || before[songID].Weight != 3 || before[liveID].Weight != 1 || before[albumID].Weight != 1 || before[other].Weight != 2 {
		t.Fatalf("bad evidence: album %d, recording %d, live %d, other album %d, artist %d", before[groupID].Weight, before[songID].Weight, before[liveID].Weight, before[albumID].Weight, before[other].Weight)
	}
	execute(t, ctx, db, `UPDATE musicbrainz.release SET status=3 WHERE id=11;
	 UPDATE musicbrainz.artist_credit_name SET artist=1 WHERE artist_credit=2;`+advance)
	_, delta := batch(t, ctx, db, 40)
	if delta[artistID].Weight != 2 || delta[other].Weight != 1 || delta[songID].Weight != 2 || delta[groupID].Weight != 1 {
		t.Fatalf("a changed credit or release status did not update all affected roots: %+v", delta)
	}
	for key, value := range delta {
		before[key] = value
	}
	_, after := batch(t, ctx, db, 0)
	if !reflect.DeepEqual(before, after) {
		t.Fatal("fresh snapshot disagrees with delta")
	}
}

func TestPackets(t *testing.T) {
	ctx, db := replica(t)
	execute(t, ctx, db, readSQL(t, "journal.sql"))
	execute(t, ctx, db, `UPDATE musicbrainz.recording_alias SET name='Blossom' WHERE id=1;
 UPDATE musicbrainz.replication_control SET current_replication_sequence=41,last_replication_date='2024-05-20 09:00:00Z'`)
	execute(t, ctx, db, `UPDATE musicbrainz.replication_control SET current_replication_sequence=42,last_replication_date='2024-05-20 10:00:00Z';
 UPDATE musicbrainz.recording SET comment='radio edit' WHERE id=1;
 DELETE FROM musicbrainz.recording WHERE id=3`)
	h, rows := batch(t, ctx, db, 40)
	if h.From != 40 || h.Kind != "delta" || h.Sequence != 42 || h.AsOf.Format(time.RFC3339) != "2024-05-20T10:00:00Z" || len(rows) != 2 || rows[songID].Version != "radio edit" || !slices.Contains(rows[songID].Aliases, "Blossom") || !rows[standaloneID].Deleted || rows[standaloneID].Title != "" {
		t.Fatalf("bad delta: %+v %+v", h, rows)
	}
}

const advance = `UPDATE musicbrainz.replication_control SET current_replication_sequence=current_replication_sequence+1,
 last_replication_date=last_replication_date+interval '1 hour'`

func TestDependencyClosure(t *testing.T) {
	ctx, db := replica(t)
	execute(t, ctx, db, readSQL(t, "journal.sql"))
	_, state := batch(t, ctx, db, 0)
	base := int64(40)
	const otherArtist = "10000000-0000-4000-8000-000000000002"
	const replacement = "30000000-0000-4000-8000-000000000009"
	step := func(edit string, want ...string) {
		t.Helper()
		execute(t, ctx, db, "SET LOCAL search_path=musicbrainz;"+edit+";"+advance)
		h, delta := batch(t, ctx, db, base)
		if h.Sequence != base+1 || h.From != base || len(delta) != len(want) {
			t.Fatalf("%s: wrong batch %+v, got %+v, want %v", edit, h, delta, want)
		}
		for _, id := range want {
			r, ok := delta[id]
			if !ok {
				t.Fatalf("%s: missing %s in %+v", edit, id, delta)
			}
			if r.Deleted {
				delete(state, id)
			} else {
				state[id] = r
			}
		}
		_, fresh := batch(t, ctx, db, 0)
		if !reflect.DeepEqual(state, fresh) {
			t.Fatalf("%s: delta application differs from snapshot\n%+v\n%+v", edit, state, fresh)
		}
		base = h.Sequence
	}
	step(`UPDATE artist_credit SET ref_count=ref_count+1`)
	step(`UPDATE artist_alias SET artist=2`, artistID, otherArtist)
	step(`UPDATE artist SET name='Star' WHERE id=1`, artistID, groupID, albumID, songID, liveID)
	step(`UPDATE artist_credit_name SET name='Star' WHERE artist_credit=1 AND position=0`, groupID, albumID, songID, liveID)
	step(`UPDATE artist_credit SET name='Star + Birch' WHERE id=1`, groupID, albumID, songID, liveID)
	step(`UPDATE release_group_alias SET release_group=2`, groupID, albumID)
	step(`UPDATE recording_alias SET recording=2`, songID, liveID)
	step(`UPDATE recording_alias SET sort_name='Alternate'`, liveID)
	step(`UPDATE release_group_alias SET sort_name='Alternate'`, albumID)
	if !slices.Contains(state[albumID].Aliases, "Alternate") || !slices.Contains(state[liveID].Aliases, "Alternate") {
		t.Fatal("missing sort alias")
	}
	step(`UPDATE release_country SET date_year=2019 WHERE release=10 AND country=1`, groupID, songID)
	step(`UPDATE release_unknown_country SET date_year=2026 WHERE release=12`, albumID, songID, liveID)
	step(`DELETE FROM release_country WHERE release=10`, groupID, songID)
	step(`UPDATE release SET release_group=2 WHERE id=11`, groupID, albumID, songID)
	step(`UPDATE medium SET release=10 WHERE id=103`, songID, liveID)
	step(`UPDATE track SET recording=2 WHERE id=1`, songID, liveID)
	step(`UPDATE release_group SET name='First' WHERE id=1`, groupID, songID, liveID)
	step(`UPDATE url SET url='https://soundcloud.com/example/changed' WHERE id=2`, songID)
	step(`INSERT INTO link_attribute VALUES (11,77)`, songID)
	if len(state[songID].SourceURLs) != 1 {
		t.Fatal("attributed streaming URL survived")
	}
	step(`DELETE FROM link_attribute WHERE link=11`, songID)
	step(`UPDATE link SET ended=true WHERE id=15`, songID)
	step(`UPDATE link_type SET entity_type0='artist' WHERE id=268`, songID)
	if len(state[songID].SourceURLs) != 0 {
		t.Fatal("inactive or non-recording link survived")
	}
	step(`UPDATE link_type SET entity_type0='recording' WHERE id=268`, songID)
	step(`UPDATE l_recording_url SET entity0=2 WHERE id=2`, songID, liveID)
	step(`UPDATE recording SET video=true WHERE id=2`, liveID)
	if _, ok := state[liveID]; ok {
		t.Fatal("video was not tombstoned")
	}
	step(`UPDATE recording SET video=false WHERE id=2`, liveID)
	step(`UPDATE recording SET gid='`+replacement+`' WHERE id=1`, songID, replacement)
	step(`DELETE FROM recording WHERE id=2; UPDATE track SET recording=1 WHERE recording=2;
       DELETE FROM recording_alias WHERE recording=2; DELETE FROM l_recording_url WHERE entity0=2`, replacement, liveID)
	_, all := batch(t, ctx, db, 40)
	if !all[songID].Deleted || !all[liveID].Deleted || all[replacement].Title != "Bloom" || len(all) != 7 {
		t.Fatalf("folded history: %+v", all)
	}
}

func TestJournalGuards(t *testing.T) {
	ctx, db := replica(t)
	refuse := func(from int64, want error) {
		t.Helper()
		var out bytes.Buffer
		_, err := Export(ctx, db, &out, from)
		if !errors.Is(err, want) || out.Len() != 0 {
			t.Fatalf("base %d: output=%d err=%v, want %v", from, out.Len(), err, want)
		}
	}
	refuse(39, ErrContinuity) // Snapshot-only mirror, no journal.
	execute(t, ctx, db, readSQL(t, "journal.sql"))
	refuse(39, ErrContinuity)
	refuse(40, ErrNoChanges)
	refuse(41, ErrContinuity)
	for _, bad := range []string{
		`UPDATE musicbrainz.artist SET name='not a packet' WHERE id=1`,
		`TRUNCATE musicbrainz.recording`,
		`UPDATE musicbrainz.replication_control SET current_replication_sequence=42`,
		`UPDATE musicbrainz.replication_control SET current_replication_sequence=41,current_schema_sequence=32`,
		`UPDATE musicbrainz.replication_control SET current_replication_sequence=41,last_replication_date='2001-01-01'`,
		advance + `;` + advance,
		`ALTER TABLE musicbrainz.medium DISABLE TRIGGER soundq_capture;` + advance,
	} {
		if _, err := db.ExecContext(ctx, bad); err == nil {
			t.Fatalf("accepted %s", bad)
		}
	}
	h, rows := batch(t, ctx, db, 0)
	if h.Sequence != 40 || rows[artistID].Title != "Áster" || rows[songID].Title != "Bloom" {
		t.Fatal("invalid packet changed replica")
	}
	execute(t, ctx, db, advance)
	if _, delta := batch(t, ctx, db, 40); len(delta) != 0 {
		t.Fatal("expected empty but witnessed packet")
	}
	execute(t, ctx, db, `UPDATE musicbrainz.artist_alias SET name='new';`+advance)
	execute(t, ctx, db, `ALTER TABLE musicbrainz.url DISABLE TRIGGER soundq_capture`)
	refuse(40, ErrContinuity)
	execute(t, ctx, db, `ALTER TABLE musicbrainz.url ENABLE ALWAYS TRIGGER soundq_capture`)
	execute(t, ctx, db, `DELETE FROM soundq_mb.packet WHERE seq=41`)
	refuse(40, ErrContinuity)
	execute(t, ctx, db, advance)
	execute(t, ctx, db, `DELETE FROM soundq_mb.touched WHERE source='artist_alias'`)
	refuse(42, ErrContinuity)
}

type brokenPipe struct{}

func (brokenPipe) Write([]byte) (int, error) { return 0, io.ErrClosedPipe }

// The next packet commits after the first bytes have left the process. The
// in-progress snapshot must not see its changed recording in a later query.
type firstWrite struct {
	bytes.Buffer
	onWrite func()
}

func (w *firstWrite) Write(p []byte) (int, error) {
	if w.Len() == 0 {
		w.onWrite()
	}
	return w.Buffer.Write(p)
}

func TestConsistentStreamAndPages(t *testing.T) {
	ctx, db := replica(t)
	execute(t, ctx, db, readSQL(t, "journal.sql"))
	execute(t, ctx, db, `INSERT INTO musicbrainz.artist(id,gid,name,sort_name)
 SELECT i, ('50000000-0000-4000-8000-'||lpad(i::text,12,'0'))::uuid, repeat('Z',120)||i,'Z'
 FROM generate_series(100,1200) i;`+advance)
	if _, err := Export(ctx, db, brokenPipe{}, 0); !errors.Is(err, io.ErrClosedPipe) {
		t.Fatalf("broken output: %v", err)
	}
	out := firstWrite{onWrite: func() { execute(t, ctx, db, `UPDATE musicbrainz.recording SET name='New' WHERE id=1;`+advance) }}
	if _, err := Export(ctx, db, &out, 0); err != nil {
		t.Fatal(err)
	}
	h, rows := decode(t, out.Bytes())
	if h.Sequence != 41 || rows[songID].Title != "Bloom" || len(rows) != 1109 {
		t.Fatalf("mixed snapshot %+v: %d %v", h, len(rows), rows[songID])
	}
	h, rows = batch(t, ctx, db, 40)
	if h.Sequence != 42 || rows[songID].Title != "New" || len(rows) != 1102 {
		t.Fatalf("lost paged changes %+v: %d", h, len(rows))
	}
	var first, second bytes.Buffer
	if _, err := Export(ctx, db, &first, 40); err != nil {
		t.Fatal(err)
	}
	if _, err := Export(ctx, db, &second, 40); err != nil || !bytes.Equal(first.Bytes(), second.Bytes()) {
		t.Fatalf("nondeterministic replay: %v", err)
	}
	execute(t, ctx, db, `UPDATE musicbrainz.recording SET name=' ' WHERE id=1;`+advance)
	var failed bytes.Buffer
	if _, err := Export(ctx, db, &failed, 0); err == nil || failed.Len() == 0 || strings.Contains(failed.String(), `"end":true`) {
		t.Fatalf("bad row did not interrupt stream: %v", err)
	}
}

func TestUnicodeBlankNamesKeepIdentity(t *testing.T) {
	ctx, db := replica(t)
	execute(t, ctx, db, readSQL(t, "journal.sql"))
	execute(t, ctx, db, `UPDATE musicbrainz.recording SET name=chr(12288) WHERE id=1;
 UPDATE musicbrainz.artist SET name=chr(160) WHERE id=1;
 UPDATE musicbrainz.artist_credit SET name=chr(12288) WHERE id=1;
 UPDATE musicbrainz.release_group SET name=chr(160) WHERE id=1;`+advance)
	for _, from := range []int64{0, 40} {
		var out bytes.Buffer
		stats, err := Export(ctx, db, &out, from)
		if err != nil || stats.Limited < 3 {
			t.Fatalf("blank-name projection from %d: %+v %v", from, stats, err)
		}
		_, rows := decode(t, out.Bytes())
		if rows[songID].Title != "[untitled]" || rows[songID].Artist != "[unnamed artist]" || rows[artistID].Title != "[unnamed artist]" || rows[groupID].Title != "[untitled]" || rows[songID].Album != "[untitled]" || rows[liveID].Title != "Bloom" {
			t.Fatalf("sibling or placeholder identity lost from %d: %#v", from, rows[songID])
		}
	}
	execute(t, ctx, db, `UPDATE musicbrainz.recording SET name='Restored' WHERE id=1;`+advance)
	_, rows := batch(t, ctx, db, 41)
	if rows[songID].Title != "Restored" {
		t.Fatal("a corrected title did not replace its placeholder")
	}
}

func TestJournalReadRefusalIsNotLostContinuity(t *testing.T) {
	ctx, database := replica(t)
	execute(t, ctx, database, readSQL(t, "journal.sql"))
	var canSet bool
	if err := database.QueryRowContext(ctx, `SELECT pg_has_role(current_user,'pg_read_all_settings','MEMBER')`).Scan(&canSet); err != nil {
		t.Fatal(err)
	}
	if !canSet {
		t.Skip("requires a disposable fixture owner allowed to assume the reader without journal grants")
	}
	tx, err := database.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	if _, err = tx.ExecContext(ctx, `SET LOCAL ROLE pg_read_all_settings`); err != nil {
		t.Fatal(err)
	}
	err = openDelta(ctx, tx, header{From: 40, Sequence: 41, AsOf: time.Now()}, time.Time{})
	var pg interface{ SQLState() string }
	if !errors.As(err, &pg) || pg.SQLState() != "42501" || errors.Is(err, ErrContinuity) {
		t.Fatalf("permission refusal misreported: %v", err)
	}
}

func TestInvalidSnapshot(t *testing.T) {
	ctx, db := replica(t)
	for _, bad := range []string{
		`UPDATE musicbrainz.replication_control SET current_schema_sequence=32`,
		`UPDATE musicbrainz.replication_control SET current_replication_sequence=NULL`,
		`UPDATE musicbrainz.replication_control SET last_replication_date=NULL`,
		`INSERT INTO musicbrainz.replication_control VALUES (2,31,41,'2025-01-01')`,
		`UPDATE musicbrainz.recording SET gid='00000000-0000-0000-0000-000000000000' WHERE id=1`,
		`DELETE FROM musicbrainz.artist WHERE id=1`,
		`DELETE FROM musicbrainz.artist; DELETE FROM musicbrainz.recording; DELETE FROM musicbrainz.release_group`,
	} {
		execute(t, ctx, db, bad)
		var out bytes.Buffer
		if _, err := Export(ctx, db, &out, 0); err == nil || strings.Contains(out.String(), `"end":true`) {
			t.Fatalf("accepted %s", bad)
		}
		execute(t, ctx, db, `DELETE FROM musicbrainz.replication_control WHERE id=2;
   UPDATE musicbrainz.replication_control SET current_schema_sequence=31,current_replication_sequence=40,last_replication_date='2024-05-20 08:00Z' WHERE id=1;
   UPDATE musicbrainz.recording SET gid='`+songID+`' WHERE id=1;
   INSERT INTO musicbrainz.artist(id,gid,name,sort_name,comment) VALUES (1,'`+artistID+`','Áster','Aster','duo') ON CONFLICT DO NOTHING`)
	}
}
