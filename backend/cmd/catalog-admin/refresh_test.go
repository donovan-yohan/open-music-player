package main

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"net/url"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/testutil/pgfixture"
)

// Derive the final URL from the actual guarded peer, never an inherited application DSN.
func checkedURL(t *testing.T, ctx context.Context, dsn string, peer *db.DB) string {
	t.Helper()
	var name string
	if err := peer.QueryRowContext(ctx, "SELECT current_database()").Scan(&name); err != nil || !strings.HasPrefix(name, "omp_fixture_") {
		t.Fatal("invalid fixture database")
	}
	u, err := url.Parse(dsn)
	if err != nil {
		t.Fatal("expected explicit fixture DSN")
	}
	u.Path, u.RawPath, u.RawQuery = "/"+name, "", "sslmode=disable"
	if err = db.CheckDSNNotProtected(u.String()); err != nil {
		t.Fatal(err)
	}
	raw, err := sql.Open("postgres", u.String())
	if err != nil {
		t.Fatal("open disposable peer")
	}
	defer raw.Close()
	var actual, role string
	if err = raw.QueryRowContext(ctx, "SELECT current_database(),current_user").Scan(&actual, &role); err != nil || actual != name || role != u.User.Username() {
		t.Fatal("derived target changed")
	}
	if err = (&db.DB{DB: raw}).CheckDatabaseNotProtected(ctx); err != nil {
		t.Fatal(err)
	}
	return u.String()
}

func TestRefreshRequiresFullHistory(t *testing.T) {
	dsn := os.Getenv("OMP_POSTGRES_TEST_DSN")
	if dsn == "" {
		t.Skip("requires an explicitly disposable loopback DSN")
	}
	src := pgfixture.NewMigratedDatabase(t, dsn)
	dst := pgfixture.NewMigratedDatabase(t, dsn)
	ctx, cancel := context.WithTimeout(t.Context(), 40*time.Second)
	defer cancel()
	source := checkedURL(t, ctx, dsn, src)
	target := checkedURL(t, ctx, dsn, dst)
	env := map[string]string{"SOUNDQ_CATALOG_DSN": target, "SOUNDQ_MB_REPLICA_URL": source}
	call := func(failure string, args ...string) map[string]any {
		t.Helper()
		var out bytes.Buffer
		err := run(ctx, args, func(k string) string { return env[k] }, nil, &out)
		if failure != "" {
			if err == nil || out.Len() != 0 || !strings.Contains(err.Error(), failure) || strings.Contains(err.Error(), "postgres://") {
				t.Fatalf("unexpected response for %v (wanted safe %s)", args, failure)
			}
			return nil
		}
		var body map[string]any
		if err != nil || json.Unmarshal(out.Bytes(), &body) != nil {
			t.Fatalf("%v failed: %v", args, err)
		}
		return body
	}
	exec := func(q string) {
		t.Helper()
		if _, err := src.ExecContext(ctx, q); err != nil {
			t.Fatal(err)
		}
	}
	for _, path := range []string{"testdata/replica.sql", "journal.sql"} {
		b, err := os.ReadFile("../../internal/mbexport/" + path)
		if err != nil {
			t.Fatal(err)
		}
		exec(string(b))
	}
	call("bootstrap", "refresh")
	env["SOUNDQ_MB_REPLICA_URL"] = target
	call("separate", "refresh", "-bootstrap")
	env["SOUNDQ_MB_REPLICA_URL"] = source
	first := call("", "refresh", "-bootstrap")
	if first["sequence"] != float64(40) || first["rows"] != float64(8) {
		t.Fatalf("snapshot %+v", first)
	}
	call("already", "refresh", "-bootstrap")
	steady := call("", "refresh")
	if steady["sequence"] != first["sequence"] || steady["digest"] != first["digest"] || steady["changed"] != float64(0) {
		t.Fatal("unchanged refresh re-published")
	}
	const advance = `UPDATE musicbrainz.replication_control SET current_replication_sequence=current_replication_sequence+1,last_replication_date=last_replication_date+interval '1 hour'`
	exec(`UPDATE musicbrainz.recording SET name='Renamed' WHERE id=1;` + advance)
	exec(`DELETE FROM musicbrainz.recording WHERE id=3;` + advance)
	next := call("", "refresh")
	if next["sequence"] != float64(42) || next["changed"] != float64(1) || next["removed"] != float64(1) {
		t.Fatalf("delta %+v", next)
	}
	var title string
	if err := dst.QueryRowContext(ctx, `SELECT record->>'title' FROM catalog_entries WHERE mbid='30000000-0000-4000-8000-000000000001'`).Scan(&title); err != nil || title != "Renamed" {
		t.Fatal("changed title not served")
	}
	unchanged := func() {
		t.Helper()
		s := call("", "status")
		if s["sequence"] != next["sequence"] || s["digest"] != next["digest"] {
			t.Fatal("damaged last publication")
		}
	}
	exec(advance)
	exec(`UPDATE soundq_mb.packet SET as_of=as_of-interval '1 minute' WHERE seq=42`)
	call("continuity", "refresh")
	unchanged()
	exec(`UPDATE soundq_mb.packet SET as_of=as_of+interval '1 minute' WHERE seq=42`)
	exec(advance)
	exec(`DELETE FROM soundq_mb.packet WHERE seq=43`)
	call("continuity", "refresh")
	unchanged()
}
