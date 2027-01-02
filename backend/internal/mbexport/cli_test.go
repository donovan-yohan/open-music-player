package mbexport

import (
	"bytes"
	"database/sql"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/openmusicplayer/backend/internal/db"
)

func TestCatalogExportCLI(t *testing.T) {
	ctx, owner := replica(t)
	execute(t, ctx, owner, readSQL(t, "testdata/tracklists.sql"))
	execute(t, ctx, owner, readSQL(t, "journal.sql"))
	var dbName string
	var canReadAll bool
	if err := owner.QueryRowContext(ctx, `SELECT current_database(),pg_has_role(current_user,'pg_read_all_data','MEMBER')`).Scan(&dbName, &canReadAll); err != nil {
		t.Fatal(err)
	}
	u, err := url.Parse(os.Getenv("OMP_POSTGRES_TEST_DSN"))
	if err != nil || !strings.HasPrefix(dbName, "omp_fixture_") {
		t.Fatal("missing disposable peer")
	}
	u.Path, u.RawPath = "/"+dbName, ""
	q := url.Values{"sslmode": {"disable"}}
	if canReadAll {
		q.Set("role", "pg_read_all_data")
	}
	u.RawQuery = q.Encode()
	dsn := u.String()
	if err = db.CheckDSNNotProtected(dsn); err != nil {
		t.Fatal(err)
	}
	peer, err := sql.Open("postgres", dsn)
	if err != nil {
		t.Fatal("open disposable peer")
	}
	defer peer.Close()
	if err = (&db.DB{DB: peer}).CheckDatabaseNotProtected(ctx); err != nil {
		t.Fatal(err)
	}
	var actual, role string
	var canWrite bool
	err = peer.QueryRowContext(ctx, `SELECT current_database(),current_user,has_table_privilege('musicbrainz.recording','UPDATE')`).Scan(&actual, &role, &canWrite)
	if err != nil || actual != dbName || (canReadAll && (role != "pg_read_all_data" || canWrite)) {
		t.Fatalf("peer scope: %v", err)
	}
	t.Logf("fixture CLI role without UPDATE: %t", !canWrite)
	dir := t.TempDir()
	binary := filepath.Join(dir, "catalog-export")
	if output, err := exec.CommandContext(ctx, "go", "build", "-o", binary, "../../cmd/catalog-export").CombinedOutput(); err != nil {
		t.Fatalf("build: %v %s", err, output)
	}
	var message string
	run := func(exit int, source string, args ...string) []byte {
		t.Helper()
		c := exec.CommandContext(ctx, binary, args...)
		c.Env = []string{"SOUNDQ_MB_REPLICA_URL=" + source}
		var stderr bytes.Buffer
		c.Stderr = &stderr
		data, err := c.Output()
		message = stderr.String()
		if strings.Contains(stderr.String(), "postgres://") || strings.Contains(stderr.String(), "marker-private") {
			t.Fatal("database URL or credentials in CLI output")
		}
		if c.ProcessState == nil || c.ProcessState.ExitCode() != exit || (exit != 0 && len(data) != 0) {
			t.Fatalf("export %v: %v, stderr=%s", args, err, stderr.String())
		}
		return data
	}
	run(2, "", "-snapshot")
	run(2, "postgres://marker-private@bad.invalid/fixture", "-snapshot")
	run(2, dsn, "-snapshot", "-from", "40")
	run(2, dsn, "-from", "0")
	run(2, dsn, "-snapshot", "-tracklists")
	data := run(0, dsn, "-snapshot")
	if h, rows := decode(t, data); h.Sequence != 40 || rows[songID].Title != "Bloom" {
		t.Fatal("CLI snapshot")
	}
	if data = run(0, dsn, "-tracklists"); !bytes.HasPrefix(data, []byte(`{"format":"soundq-tracklists-v1","schema":31,"kind":"snapshot","from":0,"sequence":40,`)) ||
		!bytes.Contains(data, []byte(`"end":true`)) || !strings.Contains(message, "sequence=40 rows=11") {
		t.Fatalf("CLI tracklists: %s\n%.300s", message, data)
	}
	path := filepath.Join(dir, "batch.ndjson")
	execute(t, ctx, owner, `UPDATE musicbrainz.recording SET comment='Remix' WHERE id=1;`+advance)
	if data = run(0, dsn, "-from", "40", "-out", path); len(data) != 0 {
		t.Fatal("file export leaked to stdout")
	}
	saved, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if h, rows := decode(t, saved); h.Sequence != 41 || len(rows) != 1 || rows[songID].Version != "Remix" {
		t.Fatal("CLI delta")
	}
	run(3, dsn, "-from", "41", "-out", path)
	run(1, dsn, "-from", "39", "-out", path)
	execute(t, ctx, owner, `UPDATE musicbrainz.recording SET name='' WHERE id=1;`+advance)
	run(1, dsn, "-from", "41", "-out", path)
	if strings.TrimSpace(message) != "invalid song "+songID {
		t.Fatalf("missing public row diagnostic: %q", message)
	}
	if after, err := os.ReadFile(path); err != nil || !bytes.Equal(saved, after) {
		t.Fatal("failed command replaced last good file")
	}
	if temp, err := filepath.Glob(filepath.Join(dir, ".catalog-export-*")); err != nil || len(temp) > 0 {
		t.Fatal("temporary file leak")
	}
}
