package api

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
	"net/http"
	"net/http/httptest"
	"slices"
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
	events          *stemRevisionEvents
	statAborted     chan struct{}
	storeKey        string
	abortAtStore    bool
	deadline        time.Duration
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
	c.events = &stemRevisionEvents{}
	if plan != nil && plan.events != nil {
		c.events = plan.events
	}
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
	if tx.plan != nil && tx.plan.abortAtStore {
		close(tx.plan.terminal.entered)
		<-tx.plan.terminal.proceed
	}
	return tx.Tx.Rollback()
}

func (f *stemBudgetFixture) StatObject(ctx context.Context, key string) (*storage.ObjectInfo, error) {
	f.record(stemBudgetCalls{stats: 1})
	plan := budgetPlan(ctx)
	if plan != nil && plan.events != nil {
		plan.events.record("stat:" + key)
	}
	if plan != nil && plan.store != nil && key == plan.storeKey {
		close(plan.store.entered)
		select {
		case <-plan.store.proceed:
		case <-ctx.Done():
			plan.events.record("stat:" + ctx.Err().Error())
			if plan.abortAtStore {
				// Make database/sql's asynchronous rollback win before the
				// callback returns and the repository's defer can run.
				<-plan.terminal.entered
				close(plan.statAborted)
			}
			if key != f.state.key {
				// A storage adapter need not return a context error when the
				// budget expires; even a wrong-size result is inconclusive.
				return &storage.ObjectInfo{}, nil
			}
			return nil, ctx.Err()
		}
	}
	return &storage.ObjectInfo{Size: f.sizes[key]}, nil
}

func (f *stemBudgetFixture) PresignGetObject(ctx context.Context, key string, _ time.Duration) (string, error) {
	f.record(stemBudgetCalls{signs: 1})
	if plan := budgetPlan(ctx); plan != nil && plan.events != nil {
		plan.events.record("sign:" + key)
	}
	return "https://objects.invalid/" + key, nil
}

func TestStemsPlaybackRevisionConnectionBudget(t *testing.T) {
	for _, mode := range []string{"canceled-rollback", "source-stat-deadline", "member-stat-deadline", "commit-error", "commit"} {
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
				plan.events = &stemRevisionEvents{}
				ctx := t.Context()
				var cancel context.CancelFunc
				if plan.deadline > 0 {
					ctx, cancel = context.WithTimeout(ctx, plan.deadline)
				} else {
					ctx, cancel = context.WithCancel(ctx)
				}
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
				stemBudgetWait(t, plan.store.entered, "held StatObject")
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

			first := &stemBudgetPlan{store: newStemBudgetGate(), terminal: newStemBudgetGate(), storeKey: state.key, commitErr: mode == "commit-error"}
			if mode == "source-stat-deadline" || mode == "member-stat-deadline" {
				first.deadline = time.Second
			}
			first.abortAtStore = mode == "canceled-rollback" || first.deadline > 0
			if first.abortAtStore {
				first.statAborted = make(chan struct{})
			}
			wantStats := 2
			if mode == "member-stat-deadline" {
				first.storeKey = members[0].Key
				wantStats++ // original source before the held first member
			}
			second := &stemBudgetPlan{store: newStemBudgetGate(), storeKey: state.key}
			firstRec, firstDone, cancelFirst := startHeld(first)
			secondRec, secondDone, _ := startHeld(second)
			if got := f.counts(); got != (stemBudgetCalls{begins: 2, queries: 4, stats: wantStats}) || raw.Stats().InUse != 2 {
				t.Fatalf("expected two transactions parked in generated store: calls=%+v pool=%+v", got, raw.Stats())
			}
			assertBusy("both object stats held")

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

			switch {
			case mode == "canceled-rollback":
				cancelFirst()
			case first.deadline == 0:
				first.store.release()
			}
			stemBudgetWait(t, first.terminal.entered, "driver transaction settlement")
			if first.abortAtStore {
				stemBudgetWait(t, first.statAborted, "StatObject observing the ended budget")
				// The canceled callback may already have returned; a plain
				// deferred Tx.Rollback can now return ErrTxDone too early.
				select {
				case <-firstDone:
					t.Fatal("canceled request returned while driver rollback was still held")
				case <-time.After(100 * time.Millisecond):
				}
			}
			assertBusy("driver settlement held")
			var wantAbort []string
			if first.abortAtStore {
				cause := context.Canceled
				if first.deadline > 0 {
					cause = context.DeadlineExceeded
				}
				wantAbort = []string{"begin", "snapshot", "worker-row", "stat:" + state.key}
				if first.storeKey != state.key {
					wantAbort = append(wantAbort, "stat:"+first.storeKey)
				}
				wantAbort = append(wantAbort, "stat:"+cause.Error(), "rollback")
			}
			first.terminal.release()
			if first.abortAtStore {
				// Observe while database/sql can be recording its rollback.
				got := first.events.snapshot()
				if !slices.Equal(got, wantAbort) && !slices.Equal(got, wantAbort[:len(wantAbort)-1]) {
					t.Fatalf("unexpected live cancellation ordering: %v, want prefix of %v", got, wantAbort)
				}
			}
			stemBudgetWait(t, firstDone, "first request after driver settlement")
			if first.abortAtStore {
				if got := first.events.snapshot(); !slices.Equal(got, wantAbort) {
					t.Fatalf("cancellation must roll back without more IO or a final lock: got %v want %v", got, wantAbort)
				}
				t.Log("object Stat saw cancellation; rollback settled before refusal without presigns, final lock or commit")
			}
			switch mode {
			case "canceled-rollback", "source-stat-deadline", "member-stat-deadline", "commit-error":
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
