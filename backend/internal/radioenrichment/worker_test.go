package radioenrichment

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
	"github.com/openmusicplayer/backend/internal/radio"
	"github.com/openmusicplayer/backend/internal/reccobeats"
	"github.com/openmusicplayer/backend/internal/testutil/pgfixture"
)

const (
	firstID      = "10000000-1111-4111-8111-111111111111"
	variantID    = "50000000-1111-4111-8111-111111111111"
	negativeID   = "40000000-1111-4111-8111-111111111111"
	secondID     = "20000000-1111-4111-8111-111111111111"
	releaseID    = "30000000-1111-4111-8111-111111111111"
	code         = "ZZABC2600001"
	measurements = `"tempo":134,"energy":0.5,"valence":0,"danceability":1,"acousticness":0.2,"instrumentalness":0,"mode":0`
	metadata     = `"trackTitle":"Fixture","artists":[{"name":"Ensemble"}],"durationMs":180000`
	tracksURL    = "https://api.reccobeats.com/v1/track?ids=" + code
	featuresURL  = "https://api.reccobeats.com/v1/audio-features?ids=" + code
)

func mbURL(id string) string {
	return "https://musicbrainz.org/ws/2/recording/" + id + "?fmt=json&inc=isrcs"
}

type fakeProvider struct {
	calls          []string
	status         int
	beforeReturn   func()
	empty, noCodes bool
	beforeFeatures func()
	longRelease    bool
	conflict       bool
}

func (f *fakeProvider) RoundTrip(req *http.Request) (*http.Response, error) {
	if req.Method != "GET" || req.Body != nil || req.Header.Get("Authorization") != "" || req.Header.Get("Cookie") != "" {
		return nil, errors.New("unexpected provider request")
	}
	target := req.URL.String()
	f.calls = append(f.calls, target)
	response := &http.Response{Header: make(http.Header), StatusCode: 200}
	var body string
	const release = `{"id":"` + releaseID + `","isrc":"` + code + `",`
	switch target {
	case mbURL(firstID), mbURL(secondID), mbURL(negativeID), mbURL(variantID):
		codes := `["` + code + `"]`
		if f.noCodes {
			codes = `[]`
		}
		body = fmt.Sprintf(`{"id":"%s","isrcs":%s}`, strings.TrimPrefix(req.URL.Path, "/ws/2/recording/"), codes)
	case tracksURL:
		body = `{"content":[` + release + metadata + `}]}`
		if f.longRelease {
			body = strings.Replace(body, "180000", "185000", 1)
		}
		if f.conflict {
			other := strings.Replace(release, releaseID, secondID, 1) + strings.Replace(metadata, "180000", "182000", 1)
			body = strings.TrimSuffix(body, "]}") + "," + other + "}]}"
		}
	case featuresURL:
		if f.beforeFeatures != nil {
			f.beforeFeatures()
		}
		body = `{"content":[` + release + measurements + `}]}`
		if f.conflict {
			other := strings.Replace(release, releaseID, secondID, 1) + strings.Replace(measurements, "134", "85", 1)
			body = strings.TrimSuffix(body, "]}") + "," + other + "}]}"
		}
		if f.empty {
			body = `{"content":[]}`
		}
	default:
		return nil, errors.New("unexpected provider URL")
	}
	response.Body = io.NopCloser(strings.NewReader(body))
	if f.status != 0 {
		response.StatusCode = f.status
		response.Header.Set("Retry-After", "7200")
	}
	if f.beforeReturn != nil {
		f.beforeReturn()
	}
	return response, nil
}

func TestCachedReleaseDuration(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		for _, order := range [][]int{{176000, 178000, 182000}, {182000, 178000, 176000}} {
			var rows []reccobeats.Recording
			for _, ms := range order {
				rows = append(rows, reccobeats.Recording{MBID: firstID, Title: "Fixture", Artist: "Ensemble", DurationMS: ms})
			}
			entries, err := collect(t.Context(), nil, &fakeProvider{}, rows, map[string][]string{firstID: {code}})
			if err != nil || len(entries) != 1 {
				t.Fatalf("collect: %d entries, %v", len(entries), err)
			}
			raw, err := json.Marshal(entries)
			if err != nil {
				t.Fatal(err)
			}
			var saved []reccobeats.Entry
			if err := json.Unmarshal(raw, &saved); err != nil {
				t.Fatal(err)
			}
			catalog, err := reccobeats.NewCatalog(slices.Values(saved))
			if err != nil {
				t.Fatal(err)
			}
			for _, ms := range []int{176000, 177999, 178000, 180000, 182000, 182001} {
				_, ok := catalog.Lookup(firstID, "Fixture", "Ensemble", ms)
				if ok != (ms >= 178000 && ms <= 182000) {
					t.Errorf("copies %v, provider 180000, lookup %d: got %t", order, ms, ok)
				}
			}
		}
	})
}

func TestRetryAfter(t *testing.T) {
	for _, tc := range []struct {
		value string
		want  time.Duration
	}{
		{"", time.Hour}, {"2", time.Hour}, {"7200", 2 * time.Hour}, {"9999999999999999999999999", time.Duration(1<<63 - 1)},
		{"9999999999999999999999999x", time.Hour}, {"9999999999", time.Duration(1<<63 - 1)},
	} {
		for _, err := range []error{&providerBackoff{tc.value}, fmt.Errorf("lookup: %w", &musicbrainz.ISRCBackoff{RetryAfter: tc.value})} {
			if d := nextDelay(err); d != tc.want {
				t.Errorf("%q: %s", tc.value, d)
			}
		}
	}
	if d := nextDelay(&providerBackoff{"Fri, 31 Dec 9999 23:59:59 GMT"}); d != time.Duration(1<<63-1) {
		t.Fatalf("date overflow shortened hold: %v", d)
	}
	date := time.Now().Add(3 * time.Hour).UTC().Format(http.TimeFormat)
	if d := nextDelay(&providerBackoff{date}); d < 3*time.Hour-time.Second || d > 3*time.Hour+time.Second {
		t.Fatal(d)
	}
}

func TestCachedLinksCannotChangeProviderQuery(t *testing.T) {
	f := new(fakeProvider)
	rows := []reccobeats.Recording{{MBID: firstID, Title: "Fixture", Artist: "Ensemble", DurationMS: 180000}}
	for _, codes := range [][]string{{code + "&extra=private"}, {"secret"}, {code, code}, {}} {
		result, err := collect(t.Context(), nil, f, rows, map[string][]string{firstID: codes})
		if len(result) != 0 || (err == nil) != (len(codes) == 0) || len(f.calls) != 0 {
			t.Fatalf("result %v, err %v, calls %v", result, err, f.calls)
		}
	}
}

func TestUnmatchedReleaseSkipsFeatures(t *testing.T) {
	f := new(fakeProvider)
	rows := []reccobeats.Recording{{MBID: firstID, Title: "Fixture (Live)", Artist: "Ensemble", DurationMS: 180000}}
	result, err := collect(t.Context(), nil, f, rows, map[string][]string{firstID: {code}})
	if err != nil || len(result) != 0 || !slices.Equal(f.calls, []string{tracksURL}) {
		t.Fatalf("profiles %v, error %v, calls %v", result, err, f.calls)
	}
}

func TestPauseAfterClaimCannotRenewProviderBudget(t *testing.T) {
	for _, tc := range []struct {
		pause time.Duration
		calls []string
	}{
		// Another process could have persisted a throttle after the gate expired.
		{16 * time.Minute, nil},
		// The remaining half second cannot cover the wait for features.
		{44500 * time.Millisecond, []string{tracksURL}},
	} {
		synctest.Test(t, func(t *testing.T) {
			f := new(fakeProvider)
			w := &Worker{transport: f}
			r := reccobeats.Recording{MBID: firstID, Title: "Fixture", Artist: "Ensemble", DurationMS: 180000}
			reserved := &job{recording: r, variants: []reccobeats.Recording{r}, isrcs: []string{code}}
			j, payload, err := w.resolve(t.Context(), func(ctx context.Context) (*job, error) {
				deadline, ok := ctx.Deadline()
				if !ok || time.Until(deadline) != 45*time.Second {
					t.Error("claim did not share the provider budget")
				}
				time.Sleep(tc.pause)
				return reserved, nil
			})
			if j != reserved || payload != nil || !errors.Is(err, context.DeadlineExceeded) || !slices.Equal(f.calls, tc.calls) {
				t.Fatalf("pause %s: %v, calls %v", tc.pause, err, f.calls)
			}
		})
	}
}

// A suspended process can resume before the timer goroutine runs.
type elapsedDeadline struct{ context.Context }

func (elapsedDeadline) Deadline() (time.Time, bool) { return time.Unix(1, 0), true }

func TestExpiredProviderDispatch(t *testing.T) {
	f := new(fakeProvider)
	c := &client{http: &http.Client{Transport: f}}
	_, err := fetch[trackRow](elapsedDeadline{t.Context()}, c, "track", []string{code})
	if !errors.Is(err, context.DeadlineExceeded) || len(f.calls) != 0 {
		t.Fatalf("expired request: %v, calls %v", err, f.calls)
	}
}

func TestVariantConsensus(t *testing.T) {
	// Both local copies match the first release. Only the second also
	// matches the conflicting release, which must not be silently dropped.
	rows := []reccobeats.Recording{
		{MBID: firstID, Title: "Fixture", Artist: "Ensemble", DurationMS: 179000},
		{MBID: firstID, Title: "Fixture", Artist: "Ensemble", DurationMS: 180000},
	}
	for _, conflict := range []bool{true, false} {
		f := &fakeProvider{conflict: conflict}
		got, err := collect(t.Context(), musicbrainz.NewClientWithTransport(nil, f), f, rows, make(map[string][]string))
		if err != nil || !slices.Equal(f.calls, []string{mbURL(firstID), tracksURL, featuresURL}) {
			t.Fatalf("collect: %v, calls %v", err, f.calls)
		}
		if conflict && len(got) != 0 || !conflict && (len(got) != 1 || got[0].Recording != rows[0] || len(got[0].Features) != 1) {
			t.Errorf("conflict=%t: %+v", conflict, got)
		}
	}
}

func TestRadioEnrichmentPostgres(t *testing.T) {
	dsn := os.Getenv("OMP_POSTGRES_TEST_DSN")
	if dsn == "" {
		t.Skip("requires disposable PostgreSQL with CREATEDB")
	}
	database := pgfixture.NewMigratedDatabase(t, dsn)
	if err := database.Migrate(); err != nil { // idempotent upgrade over fresh schema
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	if err := database.CheckDatabaseNotProtected(ctx); err != nil {
		t.Fatal(err)
	}
	exec := func(q string, args ...any) {
		t.Helper()
		if _, err := database.ExecContext(ctx, q, args...); err != nil {
			t.Fatal(err)
		}
	}
	user, other := uuid.New(), uuid.New()
	exec(`INSERT INTO users(id,email,username,password_hash) VALUES ($1,'a@fixture.invalid','A','x'),($2,'b@fixture.invalid','B','x')`, user, other)
	insert := func(id int, mbid string, duration int, owner any, verified, edited, member bool) {
		t.Helper()
		exec(`INSERT INTO tracks(id,identity_hash,title,artist,duration_ms,mb_recording_id,mb_verified,metadata_user_edited,
            storage_key,source_file_hash,file_size_bytes,private_owner_id)
            VALUES ($1,$2,'Fixture','Ensemble',$7,$3,$4,$5,'private-storage-sentinel','sha256:'||repeat('a',64),10,$6)`, id, uuid.NewString(), mbid, verified, edited, owner, duration)
		if member {
			exec(`INSERT INTO user_library(user_id,track_id) VALUES ($1,$2)`, user, id)
		}
	}
	insert(1, uuid.NewString(), 180000, user, true, false, true)
	insert(2, uuid.NewString(), 180000, nil, false, false, true)
	insert(3, uuid.NewString(), 180000, nil, true, true, true)
	insert(4, uuid.Nil.String(), 180000, nil, true, false, true)
	insert(5, secondID, 180000, nil, true, false, false)
	insert(6, releaseID, 180000, nil, true, false, true)
	insert(7, firstID, 180000, nil, true, false, true)
	insert(8, firstID, 180000, nil, true, false, true)
	exec(`INSERT INTO user_library(user_id,track_id) VALUES ($1,7)`, other)
	exec(`INSERT INTO track_metadata_overrides(user_id,track_id,title,artist) VALUES ($1,7,'Private title','Private artist')`, user)
	path := t.TempDir() + "/pinned.json"
	if err := os.WriteFile(path, []byte(`[{"mbid":"`+releaseID+`","title":"Fixture","artist":"Ensemble","durationMs":180000,"features":[{`+measurements+`}]}]`), 0600); err != nil {
		t.Fatal(err)
	}
	pinned, err := reccobeats.Load(path)
	if err != nil {
		t.Fatal(err)
	}
	f := new(fakeProvider)
	worker := func() *Worker {
		w := New(database.DB, musicbrainz.NewClientWithTransport(nil, f), pinned)
		w.transport = f
		return w
	}
	w := worker()
	must := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	check := func(w *Worker, id string, hit bool) {
		t.Helper()
		p, ok := w.Lookup(id, "Fixture", "Ensemble", 180000)
		if ok != hit || (hit && p.BPM != 134) {
			t.Fatalf("%s profile = %+v, hit=%t", id, p, ok)
		}
	}
	calls := func(want ...string) {
		t.Helper()
		if !slices.Equal(f.calls, want) {
			t.Fatalf("provider calls %v; want %v", f.calls, want)
		}
		f.calls = nil
	}
	advance := func() { exec(`UPDATE radio_enrichment_gate SET next_at=now()-interval '1 second'`) }
	expire := func() {
		advance()
		exec(`UPDATE radio_enrichment_cache SET next_attempt=now()-interval '1 second' WHERE mbid=$1`, firstID)
	}
	t.Run("store errors preserve causes without identifiers", func(t *testing.T) {
		stale := &job{token: uuid.New()}
		checkError := func(err, cause error, operation string) {
			t.Helper()
			if !errors.Is(err, cause) || !strings.Contains(err.Error(), operation) || strings.Contains(err.Error(), stale.token.String()) {
				t.Errorf("%s: %v", operation, err)
			}
		}
		checkError(w.finish(ctx, stale, nil, true, time.Minute), sql.ErrNoRows, "settle radio gate")
		stopped, stop := context.WithCancel(ctx)
		stop()
		_, err := w.claim(stopped)
		checkError(err, context.Canceled, "begin radio claim")
		checkError(w.finish(stopped, stale, nil, true, time.Minute), context.Canceled, "begin radio settlement")
		checkError(w.reload(stopped), context.Canceled, "read radio cache revision")
	})
	check(w, releaseID, true)
	check(w, firstID, false)
	checkHold := func() {
		t.Helper()
		var now, next time.Time
		must(database.QueryRowContext(ctx, `SELECT now(), next_at FROM radio_enrichment_gate`).Scan(&now, &next))
		if hold := next.Sub(now); hold <= 119*time.Minute || hold > 2*time.Hour {
			t.Fatalf("Retry-After: 7200 lost, persisted hold %v", hold)
		}
	}
	for _, status := range []int{http.StatusTooManyRequests, http.StatusServiceUnavailable} {
		jobCtx, cancelJob := context.WithCancel(ctx)
		f.status, f.beforeReturn = status, cancelJob
		err := w.refresh(jobCtx)
		f.status, f.beforeReturn = 0, nil
		if jobCtx.Err() != context.Canceled {
			cancelJob()
			t.Fatal("transport did not cancel the job")
		}
		calls(mbURL(firstID))
		checkHold()
		var backoff *musicbrainz.ISRCBackoff
		if !errors.As(err, &backoff) || backoff.RetryAfter != "7200" {
			t.Fatalf("MusicBrainz HTTP %d lost backoff: %v", status, err)
		}
		expire()
	}
	f.beforeFeatures = func() { must(worker().refresh(ctx)) } // competing process cannot start a second job
	must(w.refresh(ctx))
	f.beforeFeatures = nil
	calls(mbURL(firstID), tracksURL, featuresURL)
	must(w.reload(ctx))
	check(w, firstID, true)
	if _, ok := w.Lookup(firstID, "Private title", "Private artist", 180000); ok {
		t.Fatal("display edit qualified")
	}
	repo := db.NewLibraryRepository(database).WithRadioCatalog(w)
	req, err := radio.NewModeRequest([]int64{7}, nil, 2, radio.Playlist)
	must(err)
	seeds, _, err := repo.RadioCandidates(ctx, user, req)
	must(err)
	if len(seeds) != 1 || seeds[0].Features.Vibe == nil || seeds[0].Features.Vibe.Energy != 0.5 {
		t.Fatalf("radio did not consume profile: %+v", seeds)
	}
	w = worker()
	must(w.reload(ctx))
	check(w, firstID, true)
	advance()
	must(w.refresh(ctx))
	calls()
	exec(`INSERT INTO user_library(user_id,track_id) VALUES ($1,5)`, other)
	// Let the scheduler pick up a new membership. Reads during publication
	// must neither block on the provider nor race the catalog swap.
	runCtx, stop := context.WithTimeout(ctx, 6*time.Second)
	done := make(chan struct{})
	go func() { defer close(done); w.run(runCtx, 0) }()
	for runCtx.Err() == nil {
		if _, ok := w.Lookup(secondID, "Fixture", "Ensemble", 180000); ok {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	stop()
	<-done
	check(w, secondID, true)
	calls(mbURL(secondID), tracksURL, featuresURL)
	insert(9, negativeID, 180000, nil, true, false, true)
	advance()
	f.noCodes = true
	must(w.refresh(ctx))
	calls(mbURL(negativeID))
	f.noCodes = false
	advance()
	must(w.refresh(ctx))
	calls()
	expire()
	f.status = 429
	if err := w.refresh(ctx); err == nil {
		t.Fatal("accepted throttle")
	}
	calls(tracksURL)
	checkHold()
	exec(`UPDATE radio_enrichment_cache SET next_attempt=now() WHERE mbid=$1`, firstID)
	must(worker().refresh(ctx))
	calls()
	expire()
	f.status = 0
	f.empty = true
	must(w.refresh(ctx))
	calls(tracksURL, featuresURL)
	fresh := worker()
	must(fresh.reload(ctx))
	check(fresh, firstID, true)
	// Changing eligibility in flight must fence publication, not erase the previous good row.
	expire()
	f.empty = false
	f.beforeFeatures = func() { exec(`UPDATE tracks SET metadata_user_edited=true WHERE mb_recording_id=$1`, firstID) }
	var before, after time.Time
	readStamp := func(dst *time.Time) {
		must(database.QueryRowContext(ctx, `SELECT published_at FROM radio_enrichment_cache WHERE mbid=$1`, firstID).Scan(dst))
	}
	readStamp(&before)
	must(w.refresh(ctx))
	readStamp(&after)
	calls(tracksURL, featuresURL)
	if before != after {
		t.Fatal("published after edit")
	}
	expire()
	must(w.refresh(ctx))
	calls()
	// Only the newer copy matches. A private copy must not trigger a feature read.
	insert(10, variantID, 180000, nil, true, false, true)
	insert(11, variantID, 185000, other, true, false, false)
	exec(`INSERT INTO user_library(user_id,track_id) VALUES ($1,11)`, other)
	f.longRelease = true
	f.beforeFeatures = nil
	advance()
	must(w.refresh(ctx))
	calls(mbURL(variantID), tracksURL)
	retryVariant := func() {
		advance()
		exec(`UPDATE radio_enrichment_cache SET next_attempt=now() WHERE mbid=$1`, variantID)
	}
	insert(12, variantID, 185000, nil, true, false, true)
	// The older variant stays eligible while the matched one is edited.
	f.beforeFeatures = func() { exec(`UPDATE tracks SET metadata_user_edited=true WHERE id=12`) }
	retryVariant()
	must(w.refresh(ctx))
	calls(tracksURL, featuresURL)
	var published bool
	must(database.QueryRowContext(ctx, `SELECT entry IS NOT NULL FROM radio_enrichment_cache WHERE mbid=$1`, variantID).Scan(&published))
	if published {
		t.Fatal("older copy authorized publication after the matching copy was edited")
	}
	f.beforeFeatures = nil
	exec(`UPDATE tracks SET metadata_user_edited=false WHERE id=12`)
	// Duplicate copies and private metadata must not consume the variant budget.
	insert(13, variantID, 180000, nil, true, false, true)
	for i := 0; i < maxVariants-2; i++ {
		insert(100+i, variantID, 200000+i, nil, true, false, true)
	}
	retryVariant()
	must(w.refresh(ctx))
	calls(tracksURL, featuresURL)
	restarted := worker()
	must(restarted.reload(ctx))
	if p, ok := restarted.Lookup(variantID, "Fixture", "Ensemble", 185000); !ok || p.BPM != 134 {
		t.Fatalf("newer matching variant missing: %+v", p)
	}
	check(restarted, variantID, false)
	advance()
	must(restarted.refresh(ctx))
	calls()
	// Overflow must not send a truncated job or record a 30-day miss.
	insert(1000, variantID, 220000, nil, true, false, true)
	retryVariant()
	must(restarted.refresh(ctx))
	calls()
	var reserved bool
	must(database.QueryRowContext(ctx, `SELECT entry IS NOT NULL AND next_attempt BETWEEN
        now()+interval '5 hours' AND now()+interval '6 hours' FROM radio_enrichment_cache WHERE mbid=$1`, variantID).Scan(&reserved))
	if !reserved {
		t.Fatal("overflow changed the last profile or its six-hour reservation")
	}
	exec(`UPDATE radio_enrichment_cache SET entry='{}' WHERE mbid=$1`, firstID)
	exec(`UPDATE radio_enrichment_gate SET revision=revision+1`)
	if err := fresh.reload(ctx); err == nil {
		t.Fatal("accepted bad cache")
	}
	check(fresh, firstID, true)
}
