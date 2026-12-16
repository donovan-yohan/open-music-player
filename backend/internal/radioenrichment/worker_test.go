package radioenrichment

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"slices"
	"strings"
	"testing"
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
	case mbURL(firstID), mbURL(secondID), mbURL(negativeID):
		codes := `["` + code + `"]`
		if f.noCodes {
			codes = `[]`
		}
		body = fmt.Sprintf(`{"id":"%s","isrcs":%s}`, strings.TrimPrefix(req.URL.Path, "/ws/2/recording/"), codes)
	case tracksURL:
		body = `{"content":[` + release + metadata + `}]}`
	case featuresURL:
		if f.beforeFeatures != nil {
			f.beforeFeatures()
		}
		body = `{"content":[` + release + measurements + `}]}`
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
	for _, codes := range [][]string{{code + "&extra=private"}, {"secret"}, {}} {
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
	insert := func(id int, mbid string, owner any, verified, edited, member bool) {
		t.Helper()
		exec(`INSERT INTO tracks(id,identity_hash,title,artist,duration_ms,mb_recording_id,mb_verified,metadata_user_edited,
            storage_key,source_file_hash,file_size_bytes,private_owner_id)
            VALUES ($1,$2,'Fixture','Ensemble',180000,$3,$4,$5,'private-storage-sentinel','sha256:'||repeat('a',64),10,$6)`, id, uuid.NewString(), mbid, verified, edited, owner)
		if member {
			exec(`INSERT INTO user_library(user_id,track_id) VALUES ($1,$2)`, user, id)
		}
	}
	insert(1, uuid.NewString(), user, true, false, true)
	insert(2, uuid.NewString(), nil, false, false, true)
	insert(3, uuid.NewString(), nil, true, true, true)
	insert(4, uuid.Nil.String(), nil, true, false, true)
	insert(5, secondID, nil, true, false, false)
	insert(6, releaseID, nil, true, false, true)
	insert(7, firstID, nil, true, false, true)
	insert(8, firstID, nil, true, false, true)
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
	insert(9, negativeID, nil, true, false, true)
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
	exec(`UPDATE radio_enrichment_cache SET entry='{}' WHERE mbid=$1`, firstID)
	exec(`UPDATE radio_enrichment_gate SET revision=revision+1`)
	if err := fresh.reload(ctx); err == nil {
		t.Fatal("accepted bad cache")
	}
	check(fresh, firstID, true)
}
