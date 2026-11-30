package api

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/stems"
	"github.com/openmusicplayer/backend/internal/storage"
)

var revisionPGDatabase = regexp.MustCompile(`^srpg_[0-9a-f]{24}$`)
var revisionPGPassword = regexp.MustCompile(`^[0-9a-f]{48}$`)
var revisionPGPort = regexp.MustCompile(`^[1-9][0-9]{0,4}$`)
var revisionPGMarker = regexp.MustCompile(`^[0-9a-f]{64}$`)

// Each peer guards its exact final DSN and attests its physical destination;
// only the separately attested setup peer runs the actual startup migration.
func openRevisionPG(t *testing.T, role string, trace *revisionPGTrace) *db.DB {
	t.Helper()
	base := os.Getenv("OMP_STEM_REVISION_PG_DSN")
	if base == "" {
		t.Skip("requires a disposable marker-attested OMP_STEM_REVISION_PG_DSN")
	}
	marker := os.Getenv("OMP_STEM_REVISION_PG_MARKER")
	u, err := url.Parse(base)
	if err != nil || u == nil || u.User == nil || !revisionPGMarker.MatchString(marker) || os.Getenv(db.AllowProtectedDBTestsEnv) != "" {
		t.Fatal("refusing non-disposable stems revision fixture")
	}
	name, port := u.User.Username(), u.Port()
	password, hasPassword := u.User.Password()
	if n, _ := strconv.Atoi(port); n > 65535 || !revisionPGPort.MatchString(port) ||
		!revisionPGDatabase.MatchString(name) || !hasPassword || !revisionPGPassword.MatchString(password) {
		t.Fatal("invalid disposable PostgreSQL fixture target")
	}
	canonical := url.URL{Scheme: "postgres", User: url.UserPassword(name, password), Host: "127.0.0.1:" + port,
		Path: "/" + name, RawQuery: "sslmode=disable&connect_timeout=3"}
	if canonical.String() != base {
		t.Fatal("expected exact disposable loopback PostgreSQL DSN")
	}
	q := u.Query()
	q.Set("application_name", "stem-revision-"+role)
	q.Set("statement_timeout", "12000")
	u.RawQuery = q.Encode()
	finalDSN := u.String()
	if err := db.CheckDSNNotProtected(finalDSN); err != nil {
		t.Fatal("stems revision peer DSN refused by protection guard")
	}
	var connector driver.Connector
	connector, err = pq.NewConnector(finalDSN)
	if err != nil {
		t.Fatal("configure disposable PostgreSQL peer")
	}
	if trace != nil {
		connector = revisionPGConnector{connector, trace}
	}
	raw := sql.OpenDB(connector)
	t.Cleanup(func() { _ = raw.Close() })
	if role == "setup" {
		// Startup holds its session advisory lock on a dedicated connection
		// while the schema statements use the guarded pool.
		raw.SetMaxOpenConns(2)
	} else {
		raw.SetMaxOpenConns(1)
	}
	database := &db.DB{DB: raw}
	ctx, cancel := context.WithTimeout(t.Context(), 8*time.Second)
	defer cancel()
	if err := database.CheckDatabaseNotProtected(ctx); err != nil {
		t.Fatal("stems revision peer refused by database marker guard")
	}
	var databaseName, user, comment, app, version string
	if err := database.QueryRowContext(ctx, `SELECT current_database(), current_user,
		COALESCE(shobj_description(oid,'pg_database'),''), current_setting('application_name'), current_setting('server_version_num')
		FROM pg_database WHERE datname=current_database()`).Scan(&databaseName, &user, &comment, &app, &version); err != nil ||
		databaseName != name || user != name || comment != "stem-revision-fixture:"+marker || app != "stem-revision-"+role {
		t.Fatal("stems revision peer attestation missing or mismatched")
	}
	if role != "setup" {
		m, err := database.EnvironmentMarker(ctx)
		if err != nil || m.UpdatedAt.IsZero() || m.Protected {
			t.Fatal("expected existing unprotected project marker on peer")
		}
	}
	t.Logf("attested %s PostgreSQL peer version=%s (role, database, comment and project guard checked)", role, version)
	return database
}

// This tap delegates SQL, isolation and transactions to unmodified lib/pq.
// It records the server result of the actual final query and, for a positive
// control, pauses immediately before forwarding Commit on that same backend.
// It never supplies rows or substitutes a SQLSTATE.
type revisionPGConnector struct {
	driver.Connector
	trace *revisionPGTrace
}

func (c revisionPGConnector) Connect(ctx context.Context) (driver.Conn, error) {
	native, err := c.Connector.Connect(ctx)
	if err != nil {
		return nil, err
	}
	return &revisionPGConn{native, c.trace}, nil
}

type revisionPGConn struct {
	driver.Conn
	trace *revisionPGTrace
}

func (c *revisionPGConn) BeginTx(ctx context.Context, opts driver.TxOptions) (driver.Tx, error) {
	tx, err := c.Conn.(driver.ConnBeginTx).BeginTx(ctx, opts)
	if err != nil {
		return nil, err
	}
	c.trace.add(fmt.Sprintf("begin:%s", sql.IsolationLevel(opts.Isolation)))
	return &revisionPGTx{tx, ctx, c.trace}, nil
}

func (c *revisionPGConn) QueryContext(ctx context.Context, q string, args []driver.NamedValue) (driver.Rows, error) {
	fence := strings.Contains(q, "FOR SHARE OF t, ul, s")
	if fence {
		c.trace.add("lock:entered")
	}
	rows, err := c.Conn.(driver.QueryerContext).QueryContext(ctx, q, args)
	if !fence {
		return rows, err
	}
	if err != nil {
		c.trace.lockResult(err)
		return rows, err
	}
	return &revisionPGRows{rows, c.trace, false}, nil
}

type revisionPGRows struct {
	driver.Rows
	trace *revisionPGTrace
	seen  bool
}

func (r *revisionPGRows) Next(dest []driver.Value) error {
	err := r.Rows.Next(dest)
	if !r.seen {
		r.seen = true
		r.trace.lockResult(err)
	}
	return err
}

type revisionPGTx struct {
	driver.Tx
	ctx   context.Context
	trace *revisionPGTrace
}

func (tx *revisionPGTx) Commit() error {
	tx.trace.add("commit:entered")
	if gate := tx.trace.commitGate; gate != nil {
		if err := gate.hold(tx.ctx); err != nil {
			_ = tx.Tx.Rollback()
			return err
		}
	}
	err := tx.Tx.Commit()
	if err == nil {
		tx.trace.add("commit:ok")
	}
	return err
}

func (tx *revisionPGTx) Rollback() error {
	err := tx.Tx.Rollback()
	if err == nil {
		tx.trace.add("rollback:ok")
	}
	return err
}

type revisionPGTrace struct {
	mu         sync.Mutex
	events     []string
	commitGate *revisionPGGate
}

func (p *revisionPGTrace) add(event string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.events = append(p.events, event)
}

func (p *revisionPGTrace) read() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return strings.Join(p.events, "|")
}

func (p *revisionPGTrace) lockResult(err error) {
	var pg *pq.Error
	switch {
	case err == nil:
		p.add("lock:row")
	case errors.As(err, &pg):
		p.add("lock:SQLSTATE=" + string(pg.Code))
	default:
		p.add("lock:no-row")
	}
}

type revisionPGGate struct {
	entered, release chan struct{}
	once             sync.Once
}

func newRevisionPGGate() *revisionPGGate {
	return &revisionPGGate{entered: make(chan struct{}), release: make(chan struct{})}
}

func (g *revisionPGGate) hold(ctx context.Context) error {
	close(g.entered)
	select {
	case <-g.release:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (g *revisionPGGate) open() { g.once.Do(func() { close(g.release) }) }

type revisionPGStorage struct {
	stemDownloadStore
	trace     *revisionPGTrace
	holdEvent string
	gate      *revisionPGGate
}

func (s *revisionPGStorage) at(ctx context.Context, event string) error {
	if s.gate != nil && event == s.holdEvent {
		s.trace.add("storage:held")
		err := s.gate.hold(ctx)
		s.trace.add("storage:resumed")
		return err
	}
	return nil
}

func (s *revisionPGStorage) StatObject(ctx context.Context, key string) (*storage.ObjectInfo, error) {
	if err := s.at(ctx, "stat:"+key); err != nil {
		return nil, err
	}
	return s.stemDownloadStore.StatObject(ctx, key)
}

func (s *revisionPGStorage) PresignGetObject(ctx context.Context, key string, ttl time.Duration) (string, error) {
	if err := s.at(ctx, "sign:"+key); err != nil {
		return "", err
	}
	return s.stemDownloadStore.PresignGetObject(ctx, key, ttl)
}

// The library row, rendition and worker publication are seeded in the real
// schema. In particular StoreResult builds the published JSON; the HTTP test
// doesn't insert a ready-shaped JSON status as a substitute for publication.
type revisionPGFixture struct {
	ctx        context.Context
	observer   *db.DB
	writer     *db.DB
	router     *Router
	store      *revisionPGStorage
	trace      *revisionPGTrace
	user       uuid.UUID
	track      int64
	key, hash  string
	revision   string
	generation int64
	members    []stems.Member
}

func newRevisionPGFixture(t *testing.T, setup *db.DB, trace *revisionPGTrace) *revisionPGFixture {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 16*time.Second)
	t.Cleanup(cancel)
	f := &revisionPGFixture{ctx: ctx, trace: trace, user: uuid.New(), key: storage.NewDownloadSourceKey("wav"), hash: "sha256:" + strings.Repeat("a", 64)}
	f.observer = openRevisionPG(t, "observer", nil)
	f.writer = openRevisionPG(t, "writer", nil)
	reader := openRevisionPG(t, "reader", trace)
	// Keep the insert identity even if RETURNING fails to populate f.track.
	trackIdentity := uuid.NewString()
	t.Cleanup(func() {
		cleanup, done := context.WithTimeout(context.Background(), 4*time.Second)
		defer done()
		for _, entry := range []struct {
			remove, exists string
			id             any
		}{
			{`DELETE FROM tracks WHERE identity_hash=$1`, `SELECT EXISTS(SELECT 1 FROM tracks WHERE identity_hash=$1)`, trackIdentity},
			{`DELETE FROM users WHERE id=$1`, `SELECT EXISTS(SELECT 1 FROM users WHERE id=$1)`, f.user},
		} {
			var exists bool
			if _, err := setup.ExecContext(cleanup, entry.remove, entry.id); err != nil {
				t.Errorf("cleanup owned fixture row: %v", err)
			} else if err := setup.QueryRowContext(cleanup, entry.exists, entry.id).Scan(&exists); err != nil || exists {
				t.Errorf("owned fixture row remains: %v", err)
			}
		}
	})
	if _, err := setup.ExecContext(ctx, `INSERT INTO users(id,email,username,password_hash) VALUES($1,$2,$3,'fixture')`, f.user, f.user.String()+"@example.test", f.user.String()); err != nil {
		t.Fatal(err)
	}
	const size = int64(4096)
	if err := setup.QueryRowContext(ctx, `INSERT INTO tracks(identity_hash,title,storage_key,source_file_hash,file_size_bytes) VALUES($1,'Revision qualification',$2,$3,$4) RETURNING id`, trackIdentity, f.key, f.hash, size).Scan(&f.track); err != nil {
		t.Fatal(err)
	}
	if _, err := setup.ExecContext(ctx, `INSERT INTO user_library(user_id,track_id) VALUES($1,$2)`, f.user, f.track); err != nil {
		t.Fatal(err)
	}
	repo := db.NewTrackStemsRepository(setup)
	identity := db.StemsIdentity{ChannelSet: stems.DefaultChannelSet, StemModelVersion: stems.StemModelVersionStems5}
	row, queued, _, err := repo.RequestSeparation(ctx, f.track, identity, f.key, f.hash, stemsRequestProvenance(identity))
	if err != nil || !queued {
		t.Fatalf("seed worker request: queued=%t err=%v", queued, err)
	}
	identity.Generation, identity.AttemptID = row.Generation, uuid.NewString()
	f.generation = row.Generation
	if err := repo.MarkSeparating(ctx, f.track, identity, stemsRequestProvenance(identity)); err != nil {
		t.Fatal(err)
	}
	example := downloadableStemRow(t)
	var a stems.Artifacts
	if err := json.Unmarshal(example.ArtifactsJSON, &a); err != nil {
		t.Fatal(err)
	}
	f.store = &revisionPGStorage{trace: trace, stemDownloadStore: stemDownloadStore{sizes: map[string]int64{f.key: size}}}
	for i := range a.Objects {
		m := &a.Objects[i]
		m.Key = stems.MemberKey(f.track, identity.StemModelVersion, f.hash, f.generation, m.Channel, m.SHA256)
		f.store.sizes[m.Key] = m.Bytes
	}
	f.members = a.Objects
	artifacts, err := json.Marshal(a)
	if err != nil {
		t.Fatal(err)
	}
	provenance, err := json.Marshal(map[string]string{"worker": stems.WorkerName, "worker_version": stems.WorkerVersion})
	if err != nil {
		t.Fatal(err)
	}
	if err := repo.StoreResult(ctx, f.track, db.StemsResult{
		ChannelSet: identity.ChannelSet, StemModelVersion: identity.StemModelVersion, Generation: f.generation, AttemptID: identity.AttemptID,
		SourceFileHash: f.hash, SourceStorageKey: f.key, SchemaVersion: stems.SchemaVersion, SampleRateHz: 48000, DurationMs: 1000,
		ArtifactsJSON: artifacts, ProvenanceJSON: provenance, Worker: stems.WorkerName, WorkerVersion: stems.WorkerVersion,
	}); err != nil {
		t.Fatal(err)
	}
	trackRepo, libraryRepo := db.NewTrackRepository(reader), db.NewLibraryRepository(reader)
	f.router = newStemsTestRouter(NewStemsHandlers(db.NewTrackStemsRepository(reader), nil, trackRepo, libraryRepo, f.store))
	// Issue via the real registered playback route on its own guarded peer.
	playRouter := NewRouterWithConfig(&RouterConfig{
		AuthHandlers: f.router.authHandlers, AuthService: f.router.authService,
		PlaybackHandlers: NewPlaybackHandlers(db.NewTrackRepository(setup), db.NewLibraryRepository(setup), f.store),
	})
	play := httptest.NewRecorder()
	path := "/api/v1/playback/urls"
	playRouter.ServeHTTP(play, stemRevisionRequest(t, http.MethodPost, path, fmt.Sprintf(`{"trackIds":[%d]}`, f.track), f.user).WithContext(ctx))
	var response PlaybackURLResponse
	if err := json.Unmarshal(play.Body.Bytes(), &response); err != nil || play.Code != http.StatusOK || len(response.URLs) != 1 || !stems.ValidSHA256(response.URLs[0].SourceRevision) {
		t.Fatalf("fixture playback descriptor: HTTP %d", play.Code)
	}
	f.revision = response.URLs[0].SourceRevision
	f.store.signed = nil
	return f
}

func (f *revisionPGFixture) request(t *testing.T, query string) *http.Request {
	t.Helper()
	return stemRevisionRequest(t, http.MethodGet, fmt.Sprintf("/api/v1/tracks/%d/stems%s", f.track, query), "", f.user).WithContext(f.ctx)
}

func (f *revisionPGFixture) scopedQuery() string {
	return "?includeUrls=1&sourceRevision=" + f.revision
}

func (f *revisionPGFixture) serve(t *testing.T, query string) *httptest.ResponseRecorder {
	t.Helper()
	rec := httptest.NewRecorder()
	f.router.ServeHTTP(rec, f.request(t, query))
	return rec
}

func (f *revisionPGFixture) assertURLResponse(t *testing.T, rec *httptest.ResponseRecorder, revision string) {
	t.Helper()
	var got StemsStatusResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &got); err != nil || rec.Code != http.StatusOK || rec.Header().Get("Cache-Control") != "no-store" ||
		got.PublicationSourceRevision != revision || got.TrackID != f.track || got.Generation != f.generation || got.SourceFileHash != f.hash ||
		len(got.MemberDownloads) != len(f.members) || len(f.store.signed) != len(f.members) {
		t.Fatalf("expected exact member response: status=%d revision-matches=%t members=%d signed=%d", rec.Code,
			got.PublicationSourceRevision == revision, len(got.MemberDownloads), len(f.store.signed))
	}
	for i, m := range f.members {
		d := got.MemberDownloads[i]
		if d.Key != m.Key || d.Channel != m.Channel || d.Bytes != m.Bytes || d.SHA256 != m.SHA256 || d.URL != "https://objects.invalid/"+m.Key || d.ExpiresAt.IsZero() {
			t.Fatalf("wrong exact descriptor for %s", m.Channel)
		}
	}
}

func (f *revisionPGFixture) startHeld(t *testing.T, gate *revisionPGGate) (*httptest.ResponseRecorder, <-chan struct{}) {
	t.Helper()
	rec := httptest.NewRecorder()
	req := f.request(t, f.scopedQuery())
	done := make(chan struct{})
	go func() { defer close(done); f.router.ServeHTTP(rec, req) }()
	t.Cleanup(func() { gate.open(); <-done })
	select {
	case <-gate.entered:
	case <-done:
		t.Fatalf("request completed before required gate: HTTP %d trace=%s", rec.Code, f.trace.read())
	case <-time.After(3 * time.Second):
		t.Fatal("request did not enter required gate")
	}
	return rec, done
}

func (f *revisionPGFixture) readerAt(t *testing.T, expectedSQL string) int {
	t.Helper()
	var pid int
	var state, query string
	var snapshot bool
	err := f.observer.QueryRowContext(f.ctx, `SELECT pid,state,query,backend_xmin IS NOT NULL FROM pg_stat_activity
		WHERE datname=current_database() AND application_name='stem-revision-reader'`).Scan(&pid, &state, &query, &snapshot)
	if err != nil || pid <= 0 || state != "idle in transaction" || !snapshot || !strings.Contains(query, expectedSQL) {
		t.Fatalf("server did not observe reader snapshot at expected SQL: pid=%d state=%s snapshot=%t expected=%q err=%v", pid, state, snapshot, expectedSQL, err)
	}
	return pid
}

// Known fixture mutations; every writer acts on one exact row and commits on
// an independently guarded connection. Readbacks compare the whole original
// visible tuple, not merely the revision or generation field used by the API.
func (f *revisionPGFixture) rowJSON(t *testing.T, kind string) string {
	t.Helper()
	query := `SELECT to_jsonb(t)::text FROM tracks t WHERE id=$1`
	args := []any{f.track}
	switch kind {
	case "membership":
		query = `SELECT to_jsonb(ul)::text FROM user_library ul WHERE track_id=$1 AND user_id=$2`
		args = append(args, f.user)
	case "publication":
		query = `SELECT to_jsonb(s)::text FROM track_stems s WHERE track_id=$1 AND channel_set=$2 AND stem_model_version=$3`
		args = append(args, stems.DefaultChannelSet, stems.StemModelVersionStems5)
	}
	var row string
	err := f.observer.QueryRowContext(f.ctx, query, args...).Scan(&row)
	if errors.Is(err, sql.ErrNoRows) {
		return ""
	}
	if err != nil {
		t.Fatal(err)
	}
	return row
}

func (f *revisionPGFixture) writeAway(ctx context.Context, tx *sql.Tx, kind string) (sql.Result, error) {
	switch kind {
	case "source":
		return tx.ExecContext(ctx, `UPDATE tracks SET storage_key=$2 WHERE id=$1`, f.track, storage.NewDownloadSourceKey("wav"))
	case "membership":
		return tx.ExecContext(ctx, `DELETE FROM user_library WHERE track_id=$1 AND user_id=$2`, f.track, f.user)
	case "publication":
		return tx.ExecContext(ctx, `UPDATE track_stems SET generation=generation+1,status='stale'
			WHERE track_id=$1 AND channel_set=$2 AND stem_model_version=$3`, f.track, stems.DefaultChannelSet, stems.StemModelVersionStems5)
	}
	return nil, errors.New("unknown competing mutation")
}

func requireRevisionPGWrite(result sql.Result, err error) error {
	if err != nil {
		return err
	}
	if rows, err := result.RowsAffected(); err != nil || rows != 1 {
		return fmt.Errorf("fixture writer rows=%d: %v", rows, err)
	}
	return nil
}

func (f *revisionPGFixture) writeRestore(tx *sql.Tx, kind, saved string) (sql.Result, error) {
	switch kind {
	case "source":
		return tx.ExecContext(f.ctx, `UPDATE tracks SET storage_key=$2 WHERE id=$1`, f.track, f.key)
	case "membership":
		return tx.ExecContext(f.ctx, `INSERT INTO user_library(user_id,track_id,added_at)
			VALUES($2,$1,($3::jsonb->>'added_at')::timestamptz)`, f.track, f.user, saved)
	case "publication":
		return tx.ExecContext(f.ctx, `UPDATE track_stems SET generation=$4,status='ready'
			WHERE track_id=$1 AND channel_set=$2 AND stem_model_version=$3`, f.track, stems.DefaultChannelSet, stems.StemModelVersionStems5, f.generation)
	}
	return nil, errors.New("unknown competing mutation")
}

func (f *revisionPGFixture) competingCommit(t *testing.T, change func(*sql.Tx) (sql.Result, error)) {
	t.Helper()
	tx, err := f.writer.BeginTx(f.ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	if err := requireRevisionPGWrite(change(tx)); err != nil {
		t.Fatal(err)
	}
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}
}

func TestStemsRevisionProvenanceAgainstPostgres(t *testing.T) {
	setup := openRevisionPG(t, "setup", nil)
	if err := setup.Migrate(); err != nil {
		t.Fatal(err)
	}
	post, cancel := context.WithTimeout(t.Context(), 4*time.Second)
	defer cancel()
	if err := setup.CheckDatabaseNotProtected(post); err != nil {
		t.Fatal("post-migration setup marker refused")
	}
	if marker, err := setup.EnvironmentMarker(post); err != nil || marker.UpdatedAt.IsZero() || marker.Protected {
		t.Fatal("post-migration project marker not installed")
	}
	for _, kind := range []string{"source", "membership", "publication"} {
		t.Run("writer-wins-"+kind+"-ABA", func(t *testing.T) {
			f := newRevisionPGFixture(t, setup, &revisionPGTrace{})
			before := f.rowJSON(t, kind)
			if before == "" {
				t.Fatal("fixture row missing")
			}
			gate := newRevisionPGGate()
			f.store.gate = gate
			if kind == "source" {
				f.store.holdEvent = "stat:" + f.key
			} else {
				f.store.holdEvent = "sign:" + f.members[len(f.members)-1].Key
			}
			rec, done := f.startHeld(t, gate)
			pid := f.readerAt(t, "FROM track_stems WHERE id = $1")
			f.competingCommit(t, func(tx *sql.Tx) (sql.Result, error) { return f.writeAway(f.ctx, tx, kind) })
			if f.rowJSON(t, kind) == before {
				t.Fatal("competing commit did not change visible row")
			}
			f.competingCommit(t, func(tx *sql.Tx) (sql.Result, error) { return f.writeRestore(tx, kind, before) })
			if f.rowJSON(t, kind) != before {
				t.Fatal("competing second commit did not restore the entire visible tuple")
			}
			gate.open()
			<-done
			requireStemRevisionRefusal(t, rec, http.StatusConflict, "STEMS_PUBLICATION_CHANGED")
			const order = "begin:Repeatable Read|storage:held|storage:resumed|lock:entered|lock:SQLSTATE=40001|rollback:ok"
			if got := f.trace.read(); got != order || len(f.store.signed) != len(f.members) {
				t.Fatalf("expected actual server serialization failure after objects were ready: trace=%s signs=%d", got, len(f.store.signed))
			}
			t.Logf("backend pid=%d: two real writer commits restored the entire tuple; %s; HTTP 409 no-store, no URL or provenance published", pid, f.trace.read())
			f.store.gate, f.store.signed = nil, nil
			f.assertURLResponse(t, f.serve(t, f.scopedQuery()), f.revision)
			f.store.signed = nil
			f.assertURLResponse(t, f.serve(t, "?includeUrls=1"), "")
			t.Log("fresh scoped GET and omitted legacy GET each returned exact current members")
		})
		t.Run("reader-wins-"+kind, func(t *testing.T) {
			gate := newRevisionPGGate()
			f := newRevisionPGFixture(t, setup, &revisionPGTrace{commitGate: gate})
			rec, done := f.startHeld(t, gate)
			readerPID := f.readerAt(t, "FOR SHARE OF t, ul, s")
			if got := f.trace.read(); got != "begin:Repeatable Read|lock:entered|lock:row|commit:entered" {
				t.Fatalf("commit gate not after accepted SQL lock: %s", got)
			}
			writerCtx, stop := context.WithTimeout(f.ctx, 6*time.Second)
			defer stop()
			tx, err := f.writer.BeginTx(writerCtx, nil)
			if err != nil {
				t.Fatal(err)
			}
			defer tx.Rollback()
			var writerPID int
			if err := tx.QueryRowContext(writerCtx, `SELECT pg_backend_pid()`).Scan(&writerPID); err != nil || writerPID == readerPID {
				t.Fatalf("expected independent writer backend: %v", err)
			}
			writerDone := make(chan struct{})
			var writeErr error
			go func() {
				defer close(writerDone)
				writeErr = requireRevisionPGWrite(f.writeAway(writerCtx, tx, kind))
				if writeErr == nil {
					writeErr = tx.Commit()
				}
			}()
			defer func() { gate.open(); <-writerDone }()
			f.assertWriterBlocked(t, readerPID, writerPID, writerDone, done)
			gate.open()
			<-done
			<-writerDone
			if writeErr != nil {
				t.Fatalf("writer did not commit after reader: %v", writeErr)
			}
			if got := f.trace.read(); got != "begin:Repeatable Read|lock:entered|lock:row|commit:entered|commit:ok" {
				t.Fatalf("expected actual reader commit: %s", got)
			}
			f.assertURLResponse(t, rec, f.revision)
			t.Logf("pg_blocking_pids writer=%d observed reader=%d as blocker before successful commit and HTTP 200", writerPID, readerPID)
			f.trace.commitGate, f.store.signed = nil, nil
			status, code := http.StatusConflict, "STEMS_SOURCE_CHANGED"
			if kind == "membership" {
				status, code = http.StatusNotFound, "TRACK_NOT_FOUND"
			} else if kind == "publication" {
				status, code = http.StatusConflict, "STEMS_NOT_READY"
			}
			requireStemRevisionRefusal(t, f.serve(t, f.scopedQuery()), status, code)
			if len(f.store.signed) != 0 {
				t.Fatal("new request signed after compromising writer committed")
			}
		})
	}
}

func (f *revisionPGFixture) assertWriterBlocked(t *testing.T, readerPID, writerPID int, writerDone, readerDone <-chan struct{}) {
	t.Helper()
	ctx, cancel := context.WithTimeout(f.ctx, 2*time.Second)
	defer cancel()
	tick := time.NewTicker(5 * time.Millisecond)
	defer tick.Stop()
	for {
		var blocked bool
		if err := f.observer.QueryRowContext(ctx, `SELECT $1 = ANY(pg_blocking_pids($2))`, readerPID, writerPID).Scan(&blocked); err != nil {
			t.Fatal(err)
		}
		if blocked {
			return
		}
		select {
		case <-writerDone:
			t.Fatal("competing writer escaped the still-held final row locks")
		case <-readerDone:
			t.Fatal("reader published before release of the real commit gate")
		case <-ctx.Done():
			t.Fatal("did not observe actual PostgreSQL lock contention")
		case <-tick.C:
		}
	}
}
