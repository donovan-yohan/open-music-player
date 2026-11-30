package api

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/storage"
)

// These gates belong to individual test requests. Untagged requests never
// park, so excess work on the predecessor reaches SQL and finishes promptly.
type stemBudgetGate struct {
	entered, proceed chan struct{}
	release          func()
}

func newStemBudgetGate() *stemBudgetGate {
	g := &stemBudgetGate{entered: make(chan struct{}), proceed: make(chan struct{})}
	g.release = sync.OnceFunc(func() { close(g.proceed) })
	return g
}

func stemBudgetWait(t *testing.T, signal <-chan struct{}, description string) {
	t.Helper()
	select {
	case <-signal:
	case <-time.After(2 * time.Second):
		t.Fatalf("did not observe %s", description)
	}
}

type stemBudgetPlanKey struct{}
type stemBudgetPlan struct {
	store, terminal *stemBudgetGate
	cancelAtStore   bool
	beginErr        bool
	commitErr       bool
}

func budgetPlan(ctx context.Context) *stemBudgetPlan {
	plan, _ := ctx.Value(stemBudgetPlanKey{}).(*stemBudgetPlan)
	return plan
}

type stemBudgetFixture struct {
	state *stemRevisionDB // immutable seed; each connection owns a copy
	sizes map[string]int64
	mu    sync.Mutex
	calls stemBudgetCalls
}

type stemBudgetCalls struct{ begins, queries, stats, signs int }

func (f *stemBudgetFixture) record(delta stemBudgetCalls) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls.begins += delta.begins
	f.calls.queries += delta.queries
	f.calls.stats += delta.stats
	f.calls.signs += delta.signs
}

func (f *stemBudgetFixture) counts() stemBudgetCalls {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.calls
}

func (f *stemBudgetFixture) Connect(context.Context) (driver.Conn, error) {
	seed := *f.state
	return &stemBudgetConn{stemRevisionConn: stemRevisionConn{state: &seed}, fixture: f}, nil
}

func (*stemBudgetFixture) Driver() driver.Driver { return nil }

type stemBudgetConn struct {
	stemRevisionConn
	fixture *stemBudgetFixture
}

// Match lib/pq's session interfaces. A successfully rolled-back connection
// can be returned to the pool rather than implicitly discarded by sql.Tx.
func (*stemBudgetConn) ResetSession(context.Context) error { return nil }
func (*stemBudgetConn) IsValid() bool                      { return true }

func (c *stemBudgetConn) BeginTx(ctx context.Context, opts driver.TxOptions) (driver.Tx, error) {
	c.fixture.record(stemBudgetCalls{begins: 1})
	plan := budgetPlan(ctx)
	if plan != nil && plan.beginErr {
		return nil, errors.New("fixture refused to begin")
	}
	c.state.events = nil
	tx, err := c.stemRevisionConn.BeginTx(ctx, opts)
	if err != nil {
		return nil, err
	}
	return &stemBudgetTx{Tx: tx, plan: plan}, nil
}

func (c *stemBudgetConn) QueryContext(ctx context.Context, query string, args []driver.NamedValue) (driver.Rows, error) {
	c.fixture.record(stemBudgetCalls{queries: 1})
	q := strings.Join(strings.Fields(query), " ")
	switch {
	case q == "SELECT 1":
		return revisionRow(int64(1)), nil
	case strings.HasSuffix(q, "FROM track_stems WHERE track_id = $1 AND channel_set = $2 AND stem_model_version = $3"):
		return revisionWorkerRow(c.state.row), nil
	default:
		return c.stemRevisionConn.QueryContext(ctx, query, args)
	}
}

type stemBudgetTx struct {
	driver.Tx
	plan *stemBudgetPlan
}

func (tx *stemBudgetTx) Commit() error {
	if tx.plan != nil && tx.plan.terminal != nil {
		close(tx.plan.terminal.entered)
		<-tx.plan.terminal.proceed
	}
	if err := tx.Tx.Commit(); err != nil {
		return err
	}
	if tx.plan != nil && tx.plan.commitErr {
		return errors.New("fixture commit refusal")
	}
	return nil
}

func (tx *stemBudgetTx) Rollback() error {
	if tx.plan != nil && tx.plan.cancelAtStore {
		close(tx.plan.terminal.entered)
		<-tx.plan.terminal.proceed
	}
	return tx.Tx.Rollback()
}

func (f *stemBudgetFixture) StatObject(ctx context.Context, key string) (*storage.ObjectInfo, error) {
	f.record(stemBudgetCalls{stats: 1})
	if plan := budgetPlan(ctx); plan != nil && plan.store != nil && key == f.state.key {
		close(plan.store.entered)
		select {
		case <-plan.store.proceed:
		case <-ctx.Done():
			if plan.cancelAtStore {
				// Make database/sql's asynchronous rollback win before the
				// callback returns and the repository's defer can run.
				<-plan.terminal.entered
			}
			return nil, ctx.Err()
		}
	}
	return &storage.ObjectInfo{Size: f.sizes[key]}, nil
}

func (f *stemBudgetFixture) PresignGetObject(_ context.Context, key string, _ time.Duration) (string, error) {
	f.record(stemBudgetCalls{signs: 1})
	return "https://objects.invalid/" + key, nil
}

func TestStemsPlaybackRevisionConnectionBudget(t *testing.T) {
	for _, mode := range []string{"canceled-rollback", "commit-error", "commit"} {
		t.Run(mode, func(t *testing.T) {
			state, objects, members := stemRevisionFixtureData(t, false)
			f := &stemBudgetFixture{state: state, sizes: objects.sizes}
			raw := sql.OpenDB(f)
			// Two parked reads and a real spare pool slot: an erroneous third
			// BeginTx is observable, not hidden by the test pool's own limit.
			raw.SetMaxOpenConns(3)
			t.Cleanup(func() { _ = raw.Close() })
			repo := db.NewTrackStemsRepository(&db.DB{DB: raw})
			router := newStemsTestRouter(NewStemsHandlers(repo, nil, &fakeStemsTrackRepo{}, &fakeStemsLibraryRepo{inLibrary: true}, f))
			rev := db.StoredPlaybackRevision(42, state.key, state.hash, state.size, uuid.Nil)
			const path = "/api/v1/tracks/42/stems"
			scoped := path + "?includeUrls=1&sourceRevision=" + rev

			startHeld := func(plan *stemBudgetPlan) (*httptest.ResponseRecorder, <-chan struct{}, context.CancelFunc) {
				ctx, cancel := context.WithCancel(t.Context())
				req := stemRevisionRequest(t, http.MethodGet, scoped, "", state.owner).WithContext(context.WithValue(ctx, stemBudgetPlanKey{}, plan))
				rec, done := httptest.NewRecorder(), make(chan struct{})
				go func() { defer close(done); router.ServeHTTP(rec, req) }()
				t.Cleanup(func() {
					plan.store.release()
					if plan.terminal != nil {
						plan.terminal.release()
					}
					cancel()
					<-done
				})
				stemBudgetWait(t, plan.store.entered, "generated source StatObject")
				return rec, done, cancel
			}
			serve := func(path string, plan *stemBudgetPlan) *httptest.ResponseRecorder {
				ctx, cancel := context.WithTimeout(t.Context(), time.Second)
				defer cancel()
				if plan != nil {
					ctx = context.WithValue(ctx, stemBudgetPlanKey{}, plan)
				}
				rec := httptest.NewRecorder()
				router.ServeHTTP(rec, stemRevisionRequest(t, http.MethodGet, path, "", state.owner).WithContext(ctx))
				return rec
			}
			assertBusy := func(phase string) {
				t.Helper()
				before, waiting := f.counts(), raw.Stats().WaitCount
				rec := serve(scoped, nil)
				after := f.counts()
				if after.begins != before.begins {
					t.Fatalf("%s: excess revision read entered SQL: BeginTx %d -> %d, queries %d -> %d, stats %d -> %d, signs %d -> %d, HTTP %d",
						phase, before.begins, after.begins, before.queries, after.queries, before.stats, after.stats, before.signs, after.signs, rec.Code)
				}
				if before != after || raw.Stats().WaitCount != waiting {
					t.Fatalf("%s: busy read touched SQL/storage or waited for the pool: before=%+v after=%+v", phase, before, after)
				}
				requireStemRevisionRefusal(t, rec, http.StatusServiceUnavailable, "STEMS_REVISION_BUSY")
				if rec.Header().Get("Content-Type") != "application/json" || decodeStemsBody(t, rec)["message"] != "playback revision verification is busy" {
					t.Fatalf("%s: unexpected busy response: %v %s", phase, rec.Header(), rec.Body)
				}
				t.Logf("%s: HTTP 503; no BeginTx, SQL, object IO or pool wait", phase)
			}
			assertSuccess := func(rec *httptest.ResponseRecorder) {
				t.Helper()
				body := decodeStemsBody(t, rec)
				downloads, _ := body["memberDownloads"].([]any)
				if rec.Code != http.StatusOK || body["publicationSourceRevision"] != rev || len(downloads) != len(members) {
					t.Fatalf("expected qualified signed response, got %d %s", rec.Code, rec.Body)
				}
			}

			first := &stemBudgetPlan{store: newStemBudgetGate(), terminal: newStemBudgetGate(), cancelAtStore: mode == "canceled-rollback", commitErr: mode == "commit-error"}
			second := &stemBudgetPlan{store: newStemBudgetGate()}
			firstRec, firstDone, cancelFirst := startHeld(first)
			secondRec, secondDone, _ := startHeld(second)
			if got := f.counts(); got != (stemBudgetCalls{begins: 2, queries: 4, stats: 2}) || raw.Stats().InUse != 2 {
				t.Fatalf("expected two transactions parked in generated store: calls=%+v pool=%+v", got, raw.Stats())
			}
			assertBusy("both sources held")

			ctx, cancelRead := context.WithTimeout(t.Context(), time.Second)
			defer cancelRead()
			var one int
			if err := raw.QueryRowContext(ctx, "SELECT 1").Scan(&one); err != nil || one != 1 || raw.Stats().InUse != 2 {
				t.Fatalf("unrelated same-pool read failed with two held transactions: value=%d err=%v pool=%+v", one, err, raw.Stats())
			}
			legacy := serve(path, nil)
			legacyBody := decodeStemsBody(t, legacy)
			_, hasRevision := legacyBody["publicationSourceRevision"]
			if legacy.Code != http.StatusOK || legacyBody["status"] != db.StemsStatusReady || hasRevision {
				t.Fatalf("legacy request did not bypass the revision limit: %d %s", legacy.Code, legacy.Body)
			}
			t.Log("unrelated same-pool read and registered legacy GET succeeded at the limit")

			if first.cancelAtStore {
				cancelFirst()
			} else {
				first.store.release()
			}
			stemBudgetWait(t, first.terminal.entered, "driver transaction settlement")
			if first.cancelAtStore {
				// The canceled callback may already have returned; a plain
				// deferred Tx.Rollback can now return ErrTxDone too early.
				select {
				case <-firstDone:
					t.Fatal("canceled request returned while driver rollback was still held")
				case <-time.After(100 * time.Millisecond):
				}
			}
			assertBusy("driver settlement held")
			first.terminal.release()
			stemBudgetWait(t, firstDone, "first request after driver settlement")
			switch mode {
			case "canceled-rollback":
				requireStemRevisionRefusal(t, firstRec, http.StatusConflict, "STEMS_SOURCE_CHANGED")
			case "commit-error":
				requireStemRevisionRefusal(t, firstRec, http.StatusServiceUnavailable, "STEMS_REVISION_UNAVAILABLE")
			default:
				assertSuccess(firstRec)
			}
			if raw.Stats().InUse != 1 {
				t.Fatalf("first request did not return its connection: %+v", raw.Stats())
			}
			failedBegin := serve(scoped, &stemBudgetPlan{beginErr: true})
			requireStemRevisionRefusal(t, failedBegin, http.StatusServiceUnavailable, "STEMS_REVISION_UNAVAILABLE")
			if raw.Stats().InUse != 1 {
				t.Fatalf("failed BeginTx did not return its connection: %+v", raw.Stats())
			}
			assertSuccess(serve(scoped, nil)) // Only the first request's permit is available.
			if raw.Stats().InUse != 1 {
				t.Fatalf("fresh request changed the held peer's occupancy: %+v", raw.Stats())
			}
			second.store.release()
			stemBudgetWait(t, secondDone, "second request")
			assertSuccess(secondRec)
			if raw.Stats().InUse != 0 {
				t.Fatalf("pool did not drain: %+v", raw.Stats())
			}
			t.Log("settled slot re-admitted a fresh qualified request while the peer remained held; pool drained after peer settlement")
		})
	}
}
