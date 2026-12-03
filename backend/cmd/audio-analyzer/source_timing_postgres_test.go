package main

import (
	"context"
	"database/sql"
	"encoding/json"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/analyzer"
	analysisdb "github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/processor"
	"github.com/openmusicplayer/backend/internal/storage"
)

func TestSourceTimingReceiptFollowsStoredResult(t *testing.T) {
	dsn := os.Getenv("OMP_TEST_ANALYZER_TIMING_DSN")
	if dsn == "" {
		t.Skip("set OMP_TEST_ANALYZER_TIMING_DSN to the disposable loopback analyzer_timing_test database")
	}
	connection, err := url.Parse(dsn)
	if err != nil || connection.Scheme != "postgres" || connection.Hostname() != "127.0.0.1" ||
		connection.Port() == "" || connection.Path != "/analyzer_timing_test" {
		t.Fatal("require explicit disposable loopback analyzer_timing_test database")
	}
	query, err := url.ParseQuery(connection.RawQuery)
	if err != nil {
		t.Fatal("invalid fixture connection options")
	}
	for key, values := range query {
		if len(values) != 1 || (key != "sslmode" && key != "connect_timeout") {
			t.Fatal("unsupported fixture connection option")
		}
	}
	if err := analysisdb.CheckDSNNotProtected(dsn); err != nil {
		t.Fatal(err)
	}
	raw, err := sql.Open("postgres", dsn)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = raw.Close() })
	database := &analysisdb.DB{DB: raw}
	attestTimingTestDatabase(t, database, false)
	if err := database.Migrate(); err != nil {
		t.Fatal(err)
	}
	attestTimingTestDatabase(t, database, true)

	model := filepath.Join(t.TempDir(), "unused.ckpt")
	if err := os.WriteFile(model, nil, 0600); err != nil {
		t.Fatal(err)
	}
	const rate, frames = 48000, 997
	audio := testWAVSamples(rate, frames)
	store := &replaceableTimingFixtureStore{}
	store.current.Store(timingFixtureStore{audio})
	client := newTimingFixtureClient(t, store, model)
	trackRepo, repo := analysisdb.NewTrackRepository(database), analysisdb.NewAnalysisRepository(database)
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Second)
	defer cancel()
	title := "analyzer-source-receipt-" + uuid.NewString()
	t.Cleanup(func() {
		cleanup, stop := context.WithTimeout(context.Background(), 3*time.Second)
		defer stop()
		if _, err := database.ExecContext(cleanup, `DELETE FROM tracks WHERE title = $1`, title); err != nil {
			t.Errorf("remove owned fixture: %v", err)
		}
		var remaining bool
		if err := database.QueryRowContext(cleanup, `SELECT EXISTS(SELECT 1 FROM tracks WHERE title = $1)`, title).Scan(&remaining); err != nil || remaining {
			t.Errorf("owned fixture cleanup readback: remaining=%v err=%v", remaining, err)
		}
	})
	track, _, err := trackRepo.CreateTrackFromMetadata(ctx, "Generated Audio", title, "", 123000, analysisdb.WithStorage("opaque/object", 4096))
	if err != nil {
		t.Fatal(err)
	}
	p := processor.New(&processor.ProcessorConfig{TrackRepo: trackRepo, AnalysisRepo: repo, AnalyzerClient: client, RequireAnalyzerIdentity: true})
	t.Cleanup(func() {
		cleanup, stop := context.WithTimeout(context.Background(), 5*time.Second)
		defer stop()
		if err := p.Shutdown(cleanup); err != nil {
			t.Errorf("stop owned processor: %v", err)
		}
	})
	p.SetAnalyzerIdentity(analyzerName, analyzerVersion)
	if queued, err := p.SchedulePostStoreAnalysis(ctx, track, processor.PostStoreDownload); !queued || err != nil {
		t.Fatalf("schedule analysis: %v, %v", queued, err)
	}
	first := awaitTimingFixtureResult(t, ctx, repo, track.ID)
	assertExactSourceTiming(t, &analyzer.Result{ProvenanceJSON: first.ProvenanceJSON}, audio, rate, frames)

	// Same key and same downsampled duration; the unsupported native rate
	// still produces ordinary analysis but cannot carry the first receipt.
	store.current.Store(timingFixtureStore{testWAVSamples(96000, frames*2)})
	repair, err := p.RequestAnalysisRepair(ctx, track, processor.AnalysisRepairOptions{Force: true})
	if err != nil || !repair.Queued {
		t.Fatalf("force repair: %+v, %v", repair, err)
	}
	second := awaitTimingFixtureResult(t, ctx, repo, track.ID)
	if !second.CompletedAt.Time.After(first.CompletedAt.Time) {
		t.Fatal("repair did not commit a successor result")
	}
	var stored map[string]json.RawMessage
	if err := json.Unmarshal(second.ProvenanceJSON, &stored); err != nil {
		t.Fatal(err)
	}
	if receipt, exists := stored["source_timing_receipt"]; exists {
		t.Fatalf("successful no-proof result retained the previous receipt: %s", receipt)
	}
	if string(stored["expected_analyzer"]) != `"`+analyzerName+`"` || stored["model_versions"] == nil || stored["source"] == nil {
		t.Fatalf("ordinary provenance lost on replacement: %s", second.ProvenanceJSON)
	}
}

type replaceableTimingFixtureStore struct{ current atomic.Value }

func (s *replaceableTimingFixtureStore) GetObject(ctx context.Context, key string) (io.ReadCloser, *storage.ObjectInfo, error) {
	return s.current.Load().(timingFixtureStore).GetObject(ctx, key)
}

func attestTimingTestDatabase(t *testing.T, database *analysisdb.DB, migrated bool) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	var name string
	if err := database.QueryRowContext(ctx, `SELECT current_database()`).Scan(&name); err != nil || name != "analyzer_timing_test" {
		t.Fatalf("owned database attestation failed: %s %v", name, err)
	}
	if err := database.CheckDatabaseNotProtected(ctx); err != nil {
		t.Fatal(err)
	}
	marker, err := database.EnvironmentMarker(ctx)
	if err != nil || marker.Name != "unnamed" || marker.Protected || (migrated && marker.UpdatedAt.IsZero()) {
		t.Fatalf("require disposable database marker: %+v %v", marker, err)
	}
}

func awaitTimingFixtureResult(t *testing.T, ctx context.Context, repo *analysisdb.AnalysisRepository, trackID int64) *analysisdb.TrackAnalysis {
	t.Helper()
	poll := time.NewTicker(20 * time.Millisecond)
	defer poll.Stop()
	for {
		row, err := repo.GetByTrackID(ctx, trackID)
		if err != nil {
			t.Fatal(err)
		}
		switch row.Status {
		case analysisdb.AnalysisStatusAnalyzed:
			return row
		case analysisdb.AnalysisStatusPending, analysisdb.AnalysisStatusAnalyzing:
		default:
			t.Fatalf("analysis settled as %s, error %v", row.Status, row.Error)
		}
		select {
		case <-ctx.Done():
			t.Fatalf("waiting for durable analysis result: %v", ctx.Err())
		case <-poll.C:
		}
	}
}
