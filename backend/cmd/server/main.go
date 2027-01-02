package main

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"os"
	"os/signal"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/redis/go-redis/v9"

	"github.com/openmusicplayer/backend/internal/aiassist"
	"github.com/openmusicplayer/backend/internal/analyzer"
	"github.com/openmusicplayer/backend/internal/api"
	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/cache"
	"github.com/openmusicplayer/backend/internal/config"
	"github.com/openmusicplayer/backend/internal/connect"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/discovery"
	"github.com/openmusicplayer/backend/internal/download"
	"github.com/openmusicplayer/backend/internal/health"
	"github.com/openmusicplayer/backend/internal/jam"
	"github.com/openmusicplayer/backend/internal/listenbrainz"
	"github.com/openmusicplayer/backend/internal/logger"
	"github.com/openmusicplayer/backend/internal/matcher"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/metrics"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
	"github.com/openmusicplayer/backend/internal/observability"
	"github.com/openmusicplayer/backend/internal/playlistimport"
	"github.com/openmusicplayer/backend/internal/podcast"
	"github.com/openmusicplayer/backend/internal/preview"
	"github.com/openmusicplayer/backend/internal/processor"
	"github.com/openmusicplayer/backend/internal/queue"
	"github.com/openmusicplayer/backend/internal/radioenrichment"
	"github.com/openmusicplayer/backend/internal/reccobeats"
	"github.com/openmusicplayer/backend/internal/research"
	"github.com/openmusicplayer/backend/internal/romaji/indexer"
	"github.com/openmusicplayer/backend/internal/search"
	"github.com/openmusicplayer/backend/internal/stems"
	"github.com/openmusicplayer/backend/internal/storage"
	"github.com/openmusicplayer/backend/internal/websocket"
)

const version = "1.0.0"

var processStarted = time.Now()

// Release radar uses the existing durable database: Redis's evicting public
// metadata cache cannot own a daily attempt. Deploy this registered backend
// path before the automatic native Discover consumer.
func newReleaseRadarHandlers(seeds discovery.RadarSeedReader, membership discovery.RadarMembershipReader, catalog discovery.RadarCatalog, database *db.DB, index *metadataindex.Index) *api.ReleaseRadarHandlers {
	return api.NewReleaseRadarHandlers(discovery.NewDailyRadarService(seeds, membership, catalog, database).WithMetadataIndex(index), membership, true)
}

// Reuse the configured cache client: Redis-off remains a registered, private,
// fail-closed feature, without a second destination or memory fallback.
func newConnectHandlers(redisCache *cache.Cache) *api.ConnectHandlers {
	if redisCache == nil {
		return api.NewConnectHandlers(nil)
	}
	return api.NewConnectHandlers(connect.NewService(redisCache.Client()))
}

// Jam uses the same configured Redis client as Connect. Missing dependencies
// remain registered and fail closed, without an in-memory capability fallback.
func newJamHandlers(database *db.DB, redisCache *cache.Cache) (*api.JamHandlers, *jam.Repository) {
	if database == nil || database.DB == nil {
		return api.NewJamHandlers(nil, nil, nil, nil), nil
	}
	repo := jam.NewRepository(database.DB)
	if redisCache == nil {
		return api.NewJamHandlers(nil, nil, nil, nil), repo
	}
	writer := connect.NewService(redisCache.Client())
	return api.NewJamHandlers(repo, jam.NewRedisLimiter(redisCache.Client()),
		func(req *http.Request) (jam.Owner, error) {
			user := auth.GetUserFromContext(req.Context())
			if user == nil {
				return jam.Owner{}, jam.ErrDenied
			}
			// Signed claims are inputs only; Jam SQL checks the current generation
			// within each operation's own users -> jams transaction.
			return jam.Owner{UserID: user.UserID, Generation: user.ConnectGeneration}, nil
		},
		func(ctx context.Context, owner jam.Owner, proof jam.Proof) error {
			err := writer.ValidateWriter(ctx, owner.UserID, owner.Generation, proof.HostDeviceID.String(), proof.LeaseID.String(), proof.WriterSecret)
			if errors.Is(err, connect.ErrUnavailable) {
				return jam.ErrUnavailable
			}
			if err != nil {
				return jam.ErrDenied
			}
			return nil
		}), repo
}

// There is no perpetual server-wide maintenance loop (analyzer startup work
// exits after reconciliation), so Jam owns one focused, cancellable timer.
func startJamCleanup(repo *jam.Repository) func() {
	if repo == nil {
		return func() {}
	}
	ctx, cancel := context.WithCancel(context.Background())
	ticker := time.NewTicker(15 * time.Minute)
	done := runJamCleanup(ctx, repo, ticker.C)
	var once sync.Once
	return func() { once.Do(func() { ticker.Stop(); cancel(); <-done }) }
}

func runJamCleanup(ctx context.Context, repo *jam.Repository, ticks <-chan time.Time) <-chan struct{} {
	done := make(chan struct{})
	go func() {
		defer close(done)
		for {
			select {
			case <-ctx.Done():
				return
			case _, ok := <-ticks:
				if !ok || ctx.Err() != nil {
					return
				}
				batchCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
				_, err := repo.PurgeRetired(batchCtx)
				cancel()
				if err != nil && ctx.Err() == nil {
					logger.Default().Error(ctx, "Jam retention cleanup failed", nil, err)
				}
			}
		}
	}()
	return done
}

const (
	// Startup drains stale rows in repeated bounded batches so queue pressure and
	// database transactions stay predictable without requiring another restart.
	startupAnalyzerRepairLimit   = 50
	startupAnalyzerRepairWorkers = 4
	startupAnalyzerRepairTimeout = 15 * time.Second
	startupAnalyzerRetryInterval = 30 * time.Second
)

type analyzerInfoClient interface {
	Info(ctx context.Context) (analyzer.Info, error)
}

type analyzerVersionStore interface {
	MarkStaleByAnalyzerVersion(ctx context.Context, analyzerName, analyzerVersion string) (int64, error)
}

type privateAnalyzerStartupStore interface {
	ReconcilePrivateAnalyzerAtStartup(ctx context.Context, observe func(context.Context) (string, string, error)) (int64, error)
}

type analyzerMaintenanceTrackStore interface {
	GetMaintenanceCandidates(ctx context.Context, includeMetadata, includeAnalysis bool, staleAfter time.Duration, limit int) ([]db.Track, error)
}

type analyzerMaintenanceProcessor interface {
	SetAnalyzerIdentity(analyzerName, analyzerVersion string)
	RequestAnalysisRepair(ctx context.Context, track *db.Track, opts processor.AnalysisRepairOptions) (processor.AnalysisRepairResult, error)
}

// sourceSelectionPlaybackRecovery adapts the Redis playback queue to the
// database lifecycle without creating a db -> queue package dependency.
type sourceSelectionPlaybackRecovery struct {
	service *queue.Service
}

func (r sourceSelectionPlaybackRecovery) EnsureSourceCandidateWithID(ctx context.Context, userID, queueItemID string, candidate download.SourceCandidate, downloadJobID, position string) error {
	_, err := r.service.EnsureSourceCandidateWithID(ctx, userID, queueItemID, queue.SourceCandidate{
		CandidateID: candidate.CandidateID, Provider: candidate.Provider, SourceID: candidate.SourceID,
		SourceURL: candidate.SourceURL, Title: candidate.Title, Artist: candidate.Artist, Album: candidate.Album,
		Uploader: candidate.Uploader, DurationMs: candidate.DurationMs, ThumbnailURL: candidate.ThumbnailURL,
		Downloadable: true, Metadata: candidate.Metadata,
	}, downloadJobID, position)
	return err
}

type analyzerMaintenanceReport struct {
	Analyzer        string
	AnalyzerVersion string
	MarkedStale     int64
	Candidates      int
	Queued          int
	Skipped         int
	Failures        int
	Batches         int
}

// newSourceQualityJudge creates the optional discovery dependency exclusively
// from the loaded server configuration. A disabled config produces nil, which
// keeps discovery on deterministic ranking.
func newSourceQualityJudge(cfg *config.Config) discovery.SourceQualityJudge {
	if cfg == nil {
		return nil
	}
	judge := discovery.NewOllamaSourceQualityJudge(discovery.OllamaSourceQualityConfig{
		Enabled: cfg.SourceQualityLLMEnabled,
		BaseURL: cfg.SourceQualityLLMBaseURL,
		Model:   cfg.SourceQualityLLMModel,
		Timeout: cfg.SourceQualityLLMTimeout,
		APIKey:  cfg.SourceQualityLLMAPIKey,
	})
	if judge == nil {
		return nil
	}
	return judge
}

// discoveryServiceConfigFromEnv reads the production-only discovery timeout
// overrides. Invalid and absent values deliberately retain library defaults.
func discoveryServiceConfigFromEnv(getenv func(string) string) discovery.ServiceConfig {
	perProviderTimeout := discoveryTimeoutFromEnv(getenv, "DISCOVERY_PER_PROVIDER_TIMEOUT_SECONDS", discovery.DefaultPerProviderTimeout)
	soundCloudTimeout := discoveryTimeoutFromEnv(getenv, "DISCOVERY_SOUNDCLOUD_TIMEOUT_SECONDS", discovery.DefaultSoundCloudTimeout)
	overallTimeout := discoveryTimeoutFromEnv(getenv, "DISCOVERY_OVERALL_TIMEOUT_SECONDS", discovery.DefaultOverallTimeout)
	metadataTimeout := discoveryTimeoutFromEnv(getenv, "DISCOVERY_YOUTUBE_MUSIC_METADATA_TIMEOUT_SECONDS", discovery.DefaultYouTubeMusicMetadataEnrichmentTimeout)
	metadataConcurrency := discoveryPositiveIntFromEnv(
		getenv,
		"DISCOVERY_YOUTUBE_MUSIC_METADATA_CONCURRENCY",
		discovery.DefaultYouTubeMusicMetadataEnrichmentConcurrency,
		discovery.MaxYouTubeMusicMetadataEnrichmentConcurrency,
	)
	return discovery.NormalizeServiceConfig(discovery.ServiceConfig{
		PerProviderTimeout:                        perProviderTimeout,
		SoundCloudTimeout:                         soundCloudTimeout,
		OverallTimeout:                            overallTimeout,
		YouTubeMusicMetadataEnrichmentTimeout:     metadataTimeout,
		YouTubeMusicMetadataEnrichmentConcurrency: metadataConcurrency,
	})
}

func discoveryTimeoutFromEnv(getenv func(string) string, key string, fallback time.Duration) time.Duration {
	seconds, err := strconv.ParseInt(strings.TrimSpace(getenv(key)), 10, 64)
	if err != nil || seconds <= 0 || seconds > (1<<63-1)/int64(time.Second) {
		return fallback
	}
	return time.Duration(seconds) * time.Second
}

func discoveryPositiveIntFromEnv(getenv func(string) string, key string, fallback, maximum int) int {
	value, err := strconv.Atoi(strings.TrimSpace(getenv(key)))
	if err != nil || value <= 0 {
		return fallback
	}
	if value > maximum {
		return maximum
	}
	return value
}

// newAgentToolsHandler wires the private research gateway independently from
// ordinary discovery. A missing service token returns nil, so no gateway route
// is registered and deterministic discovery remains untouched.
func newAgentToolsHandler(cfg *config.Config, search *discovery.Service) *discovery.AgentToolsHandler {
	if cfg == nil {
		return nil
	}
	return discovery.NewAgentToolsHandler(discovery.AgentToolsConfig{
		ServiceToken:    cfg.AgentServiceToken,
		FirecrawlAPIKey: cfg.FirecrawlAPIKey,
		Search:          search,
	})
}

type researchRuntime struct {
	handlers *api.ResearchHandlers
	worker   *research.Worker
}

func maintenanceStartupConfig(cfg *config.Config) (api.MaintenanceConfig, error) {
	if err := cfg.ValidateMaintenance(); err != nil {
		return api.MaintenanceConfig{}, err
	}
	return api.MaintenanceConfig{AdminUserIDs: cfg.MaintenanceAdminUserIDs}, nil
}

func validateResearchStartup(cfg *config.Config) error {
	if cfg == nil {
		return fmt.Errorf("research rollout config is required")
	}
	return cfg.ValidateResearchRollout()
}

func shouldStartResearchWorker(cfg *config.Config) bool {
	return cfg != nil && cfg.ResearchEnabled && cfg.ResearchWorkerEnabled
}

// newResearchRuntime keeps durable research independent from Redis, download,
// playback, and the private agent-tools gateway. The HTTP baseline uses the
// existing discovery service; model enhancement remains a bounded child process.
func newResearchRuntime(cfg *config.Config, database *db.DB, search *discovery.Service, observer api.ResearchObserver) (*researchRuntime, error) {
	if cfg == nil || database == nil || search == nil {
		return nil, fmt.Errorf("research runtime requires config, database, and discovery")
	}
	if err := validateResearchStartup(cfg); err != nil {
		return nil, err
	}
	validator := research.NewPayloadValidator()
	baseline, err := research.NewBaselineBuilder(research.BaselineBuilderConfig{
		Search:        search,
		Providers:     []string{"youtube", "soundcloud"},
		MaxProviders:  2,
		MaxCandidates: cfg.ResearchMaxCandidatesIn,
	})
	if err != nil {
		return nil, err
	}
	repository := research.NewPostgresRepository(database, research.PostgresRepositoryConfig{
		DailyUnitsPerAttempt:      int64(cfg.ResearchDailyUnitsPerAttempt),
		DailyLimit:                int64(cfg.ResearchDailyLimit),
		MaxConcurrentRunsPerUser:  cfg.ResearchMaxConcurrentPerUser,
		SurfaceDeepAgentRevisions: cfg.ResearchDeepAgentSurfaceRevisions,
	})
	runner, err := newResearchRunner(cfg)
	if err != nil {
		return nil, err
	}
	assigner, err := research.NewRolloutVariantAssigner(research.RolloutConfig{
		ResearchEnabled:     cfg.ResearchEnabled,
		DirectJudgeEnabled:  cfg.ResearchDirectJudgeEnabled,
		DeepAgentEnabled:    cfg.ResearchDeepAgentEnabled,
		DeepAgentDarkLaunch: cfg.ResearchDeepAgentDarkLaunchEnabled,
		DeepAgentCohortBPS:  cfg.ResearchDeepAgentCohortBPS,
	})
	if err != nil {
		return nil, err
	}
	service := research.NewService(research.ServiceConfig{Repository: repository, Validator: validator, VariantAssigner: assigner})
	return &researchRuntime{
		handlers: api.NewResearchHandlers(service, baseline, cfg.ResearchMaxAttempts, observer),
		worker: research.NewWorker(research.WorkerConfig{
			Repository: repository,
			Runner:     runner,
			Validator:  validator,
			WorkerID:   cfg.ResearchWorkerID,
			Capabilities: research.WorkerCapabilities{
				DirectJudge: cfg.ResearchDirectJudgeEnabled,
				DeepAgent:   cfg.ResearchDeepAgentEnabled,
			},
			PollInterval:  cfg.ResearchPollInterval,
			LeaseDuration: cfg.ResearchLeaseDuration,
			RenewInterval: cfg.ResearchRenewInterval,
			RunTimeout:    cfg.ResearchRunTimeout,
		}),
	}, nil
}

func newResearchRunner(cfg *config.Config) (research.Runner, error) {
	if cfg == nil || !cfg.ResearchEnabled || (!cfg.ResearchDirectJudgeEnabled && !cfg.ResearchDeepAgentEnabled) {
		return research.DisabledRunner{}, nil
	}
	return research.NewCommandRunner(researchCommandRunnerConfig(cfg))
}

func researchCommandRunnerConfig(cfg *config.Config) research.CommandRunnerConfig {
	return research.CommandRunnerConfig{
		Command:     cfg.ResearchCommand,
		Args:        append([]string(nil), cfg.ResearchCommandArgs...),
		Environment: cfg.ResearchChildEnvironment(),
		Budgets: research.WorkerBudgetConfig{
			MaxToolCalls:           cfg.ResearchMaxToolCalls,
			MaxModelCalls:          cfg.ResearchMaxModelCalls,
			RecursionLimit:         cfg.ResearchRecursionLimit,
			MaxCandidatesIn:        cfg.ResearchMaxCandidatesIn,
			MaxRecommendations:     cfg.ResearchMaxRecommendations,
			WallClockMs:            int(cfg.ResearchWallClock.Milliseconds()),
			MaxRequestBytes:        cfg.ResearchMaxRequestBytes,
			MaxResponseBytes:       cfg.ResearchMaxResponseBytes,
			MaxTokensPerCompletion: cfg.ResearchMaxTokens,
		},
		Stages: research.WorkerStageConfig{
			DirectJudge: cfg.ResearchDirectJudgeEnabled,
			DeepAgent:   cfg.ResearchDeepAgentEnabled,
		},
		CancelGrace: cfg.ResearchCancelGrace,
	}
}

// reconcilePrivateAnalyzerVersion gives the private transaction its own fresh
// observation on every attempt. A failed observation has no other consumers.
func reconcilePrivateAnalyzerVersion(ctx context.Context, client analyzerInfoClient, store privateAnalyzerStartupStore) (analyzerMaintenanceReport, error) {
	startupCtx, cancel := context.WithTimeout(ctx, startupAnalyzerRepairTimeout)
	defer cancel()
	var info analyzer.Info
	marked, err := store.ReconcilePrivateAnalyzerAtStartup(startupCtx, func(ctx context.Context) (string, string, error) {
		var err error
		info, err = client.Info(ctx)
		return info.Analyzer, info.AnalyzerVersion, err
	})
	if err != nil {
		return analyzerMaintenanceReport{}, err
	}
	return analyzerMaintenanceReport{Analyzer: info.Analyzer, AnalyzerVersion: info.AnalyzerVersion, MarkedStale: marked}, nil
}

// reconcileAnalyzerVersion initializes ordinary analysis and repairs public rows
// in bounded batches, without waiting for private startup or moving its fence.
// Analysis overrides are owned by the repository and are never modified here.
func reconcileAnalyzerVersion(
	ctx context.Context,
	client analyzerInfoClient,
	analysisStore analyzerVersionStore,
	tracks analyzerMaintenanceTrackStore,
	repairs analyzerMaintenanceProcessor,
) (analyzerMaintenanceReport, error) {
	report := analyzerMaintenanceReport{}
	if client == nil || analysisStore == nil || tracks == nil || repairs == nil {
		return report, nil
	}
	startupCtx, startupCancel := context.WithTimeout(ctx, startupAnalyzerRepairTimeout)
	info, err := client.Info(startupCtx)
	startupCancel()
	if err != nil {
		return report, err
	}
	report.Analyzer = info.Analyzer
	report.AnalyzerVersion = info.AnalyzerVersion
	repairs.SetAnalyzerIdentity(info.Analyzer, info.AnalyzerVersion)
	// Public scans and queue admission run outside the private startup lock.
	// An older snapshot here has no authority to move a private fence.
	markNewlyStale := func() (int64, error) {
		marked, markErr := analysisStore.MarkStaleByAnalyzerVersion(ctx, info.Analyzer, info.AnalyzerVersion)
		report.MarkedStale += marked
		return marked, markErr
	}
	if _, err := markNewlyStale(); err != nil {
		return report, err
	}
	// A song the analyzer drops turns stale again. Queue each song once per
	// scan, so an analyzer that keeps crashing cannot keep this loop running.
	queued := make(map[int64]bool)
	for {
		candidates, err := tracks.GetMaintenanceCandidates(ctx, false, true, 0, startupAnalyzerRepairLimit)
		if err != nil {
			return report, err
		}
		candidates = slices.DeleteFunc(candidates, func(track db.Track) bool { return queued[track.ID] })
		if len(candidates) == 0 {
			marked, err := markNewlyStale()
			if err != nil {
				return report, err
			}
			if marked == 0 {
				return report, nil
			}
			continue
		}
		if len(candidates) > startupAnalyzerRepairLimit {
			candidates = candidates[:startupAnalyzerRepairLimit]
		}
		report.Batches++
		report.Candidates += len(candidates)
		batchQueued, batchSkipped, batchFailures := queueAnalyzerRepairBatch(ctx, repairs, candidates, info)
		for _, id := range batchQueued {
			queued[id] = true
		}
		report.Queued += len(batchQueued)
		report.Skipped += batchSkipped
		report.Failures += batchFailures
		if batchFailures > 0 {
			return report, fmt.Errorf("%d analyzer repairs failed to queue", batchFailures)
		}
		if len(batchQueued) == 0 {
			marked, err := markNewlyStale()
			if err != nil {
				return report, err
			}
			if marked == 0 {
				return report, nil
			}
		}
	}
}

func runAnalyzerStartupMaintenance(ctx context.Context, retryInterval time.Duration, reconcilePublic, reconcilePrivate func() error, drainPrivate func()) {
	// Public scans can also retry independently; a failed public repair must
	// not invalidate a successfully committed private fence.
	var public sync.WaitGroup
	public.Go(func() {
		for ctx.Err() == nil && reconcilePublic() != nil {
			if !waitAnalyzerMaintenanceRetry(ctx, retryInterval) {
				return
			}
		}
	})
	defer public.Wait()
	for ctx.Err() == nil && reconcilePrivate() != nil {
		if !waitAnalyzerMaintenanceRetry(ctx, retryInterval) {
			return
		}
	}
	// Private workers read live identity at claim time. Don't rerun a
	// successful startup reconciliation just because the endpoint changes.
	for ctx.Err() == nil {
		drainPrivate()
		if !waitAnalyzerMaintenanceRetry(ctx, retryInterval) {
			return
		}
	}
}

func waitAnalyzerMaintenanceRetry(ctx context.Context, interval time.Duration) bool {
	select {
	case <-ctx.Done():
		return false
	case <-time.After(interval):
		return true
	}
}

// queueAnalyzerRepairBatch claims stale rows with bounded concurrency. The
// repository claim is idempotent, so concurrent startup retries can safely
// race without turning a stale batch into duplicate analyzer work.
func queueAnalyzerRepairBatch(ctx context.Context, repairs analyzerMaintenanceProcessor, candidates []db.Track, info analyzer.Info) (queued []int64, skipped, failures int) {
	type outcome struct {
		trackID int64
		queued  bool
		err     error
	}
	workers := startupAnalyzerRepairWorkers
	if workers > len(candidates) {
		workers = len(candidates)
	}
	if workers == 0 {
		return nil, 0, 0
	}

	semaphore := make(chan struct{}, workers)
	outcomes := make(chan outcome, len(candidates))
	var wg sync.WaitGroup
	for index := range candidates {
		semaphore <- struct{}{}
		track := candidates[index]
		wg.Add(1)
		go func() {
			defer wg.Done()
			defer func() { <-semaphore }()
			result, err := repairs.RequestAnalysisRepair(ctx, &track, processor.AnalysisRepairOptions{
				OnlyStale:               true,
				ExpectedAnalyzer:        info.Analyzer,
				ExpectedAnalyzerVersion: info.AnalyzerVersion,
			})
			outcomes <- outcome{trackID: track.ID, queued: result.Queued, err: err}
		}()
	}
	wg.Wait()
	close(outcomes)
	for outcome := range outcomes {
		if outcome.err != nil {
			failures++
		} else if outcome.queued {
			queued = append(queued, outcome.trackID)
		} else {
			skipped++
		}
	}
	return queued, skipped, failures
}

func main() {
	if len(os.Args) == 2 && os.Args[1] == indexer.ChildFlag {
		os.Exit(indexer.Child(os.Stdin, os.Stdout))
	}
	os.Exit(runServer())
}

// Share one startup budget across all attempts. Retry only the health GET,
// never identity validation, queue setup or worker startup.
func checkStemsStartup(ctx context.Context, client *stems.ServiceClient) error {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	for {
		info, err := client.Info(ctx)
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if err == nil {
			return stems.ValidateInfo(info)
		}
		if !errors.Is(err, stems.ErrHealthUnavailable) {
			return err
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("%w; last probe: %w", ctx.Err(), err)
		case <-time.After(500 * time.Millisecond):
		}
	}
}

func runServer() int { return runServerWithPrivateLibraryFixture(nil) }

func runServerWithPrivateLibraryFixture(binding *privateLibraryFixtureBinding) int {
	// Initialize structured logger
	log := logger.Default()
	ctx := context.Background()

	log.Info(ctx, "Starting OpenMusicPlayer server", map[string]interface{}{
		"version": version,
	})

	telemetryConfig, err := observability.ConfigFromEnv()
	if err != nil {
		log.Error(ctx, "Invalid telemetry configuration", nil, err)
		return 1
	}
	if telemetryConfig.ServiceVersion == "unknown" {
		telemetryConfig.ServiceVersion = version
	}
	telemetry, err := observability.New(ctx, telemetryConfig)
	if err != nil {
		log.Error(ctx, "Telemetry initialization failed", nil, err)
		return 1
	}
	log = telemetry.Logger(&logger.Config{Level: logger.ParseLevel(os.Getenv("LOG_LEVEL"))})
	defer func() {
		if err := telemetry.Shutdown(context.Background()); err != nil {
			log.Error(ctx, "Telemetry shutdown failed", nil, err)
		}
	}()
	cfg := config.Load()
	catalogZone, err := catalogLocation(os.Getenv("CATALOG_TIMEZONE"))
	if err != nil {
		log.Error(ctx, "Invalid catalog configuration", nil, err)
		return 1
	}
	privateLibraryMode, privateLibraryMarker := os.Getenv("PRIVATE_LIBRARY_UPLOAD_MODE"), os.Getenv("OMP_PRIVATE_FENCE_TEST_MARKER")
	if err := validatePrivateLibraryFixture(cfg, privateLibraryMode, privateLibraryMarker, binding); err != nil {
		log.Error(ctx, "Invalid private Library upload configuration", nil, err)
		return 1
	}
	fixtureAnalyzerHTTP, err := privateLibraryAnalyzerHTTPClient(cfg, privateLibraryMode)
	if err != nil {
		log.Error(ctx, "Invalid private Library analyzer configuration", nil, err)
		return 1
	}
	if fixtureAnalyzerHTTP != nil {
		defer fixtureAnalyzerHTTP.CloseIdleConnections()
	}
	podcasts, err := podcast.Configure(os.Getenv("SOUNDQ_SOURCES"), catalogZone)
	if err != nil {
		log.Warn(ctx, "Configured sources disabled", map[string]interface{}{"reason": err.Error()})
	}
	discoveryPreview, err := preview.Configure(os.Getenv("DISCOVERY_PREVIEW_DIR"), os.Getenv("DISCOVERY_PREVIEW_ON_DEMAND"))
	if err != nil {
		log.Warn(ctx, "Discovery previews disabled", map[string]interface{}{"reason": err.Error()})
	}
	maintenanceConfig, err := maintenanceStartupConfig(cfg)
	if err != nil {
		log.Error(ctx, "Invalid maintenance configuration", nil, err)
		return 1
	}
	if err := validateResearchStartup(cfg); err != nil {
		log.Error(ctx, "Invalid research rollout configuration", nil, err)
		return 1
	}

	// Initialize metrics before the research handlers so their aggregate,
	// allowlisted lifecycle observer is available from startup.
	appMetrics := metrics.New()

	// Initialize database
	database, err := db.New(cfg.DBHost, cfg.DBPort, cfg.DBUser, cfg.DBPassword, cfg.DBName)
	if err != nil {
		log.Error(ctx, "Failed to connect to database", nil, err)
		return 1
	}
	defer database.Close()
	if privateLibraryMode != "" {
		if err := attestPrivateLibraryFixture(database, cfg, privateLibraryMarker); err != nil {
			log.Error(ctx, "Private Library database fixture refused", nil, err)
			return 1
		}
	}
	log.Info(ctx, "Connected to database", map[string]interface{}{
		"host": cfg.DBHost,
		"port": cfg.DBPort,
		"name": cfg.DBName,
	})

	if err := database.Migrate(); err != nil {
		log.Error(ctx, "Failed to run migrations", nil, err)
		return 1
	}
	log.Info(ctx, "Database migrations completed", nil)
	if privateLibraryMode != "" {
		if err := attestPrivateLibraryFixture(database, cfg, privateLibraryMarker); err != nil {
			log.Error(ctx, "Migrated private Library database fixture refused", nil, err)
			return 1
		}
	}

	// Initialize optional Redis cache/queue support.
	var redisCache *cache.Cache
	if cfg.RedisEnabled {
		redisCache, err = cache.New(cfg.RedisAddr)
		if err != nil {
			log.Error(ctx, "Failed to connect to Redis", map[string]interface{}{
				"addr": cfg.RedisAddr,
			}, err)
			return 1
		}
		defer redisCache.Close()
		log.Info(ctx, "Connected to Redis", map[string]interface{}{
			"addr": cfg.RedisAddr,
		})
	} else {
		log.Info(ctx, "Redis disabled; queue, download, and cached pub/sub features will return SERVICE_DISABLED", nil)
	}

	// Initialize repositories
	userRepo := db.NewUserRepository(database)
	tokenRepo := db.NewTokenRepository(database)
	trackRepo := db.NewTrackRepository(database)
	libraryRepo := db.NewLibraryRepository(database)
	analysisRepo := db.NewAnalysisRepository(database)
	playlistRepo := db.NewPlaylistRepository(database)
	playlistSourceRepo := db.NewPlaylistSourceRepository(database)
	playlistImportRepo := playlistimport.NewImportRepository(database)
	trackSourceRepo := playlistimport.NewTrackSourceRepository(database)
	mixPlanRepo := db.NewMixPlanRepository(database)
	playEventRepo := db.NewPlayEventRepository(database)
	djLineupRepo := db.NewDJLineupRepository(database)
	djPinRepo := db.NewDJPinRepository(database)
	sourceSelectionRepo := db.NewSourceSelectionRepository(database)
	metadataOverrideRepo := db.NewTrackMetadataOverrideRepository(database)

	// Initialize services
	authService := auth.NewService(userRepo, tokenRepo, cfg.JWTSecret)
	authHandlers := auth.NewHandlers(authService)
	searchHandlers := search.NewHandlersWithMetadataOverrides(trackRepo, metadataOverrideRepo)
	mbClient := musicbrainz.NewClient(redisCache)
	var metadata *metadataindex.Index
	if path := os.Getenv("SOUNDQ_METADATA_INDEX"); path != "" {
		openCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
		metadata, err = metadataindex.Open(openCtx, path)
		cancel()
		if err != nil {
			log.Warn(ctx, "Metadata index unavailable; keeping MusicBrainz search", nil)
		} else {
			defer metadata.Close()
			info := metadata.Info()
			log.Info(ctx, "Metadata fallback enabled", map[string]interface{}{
				"sequence": info.Sequence, "asOf": info.AsOf, "rows": info.Count, "editions": info.Editions,
			})
		}
	}
	mbHandlers := musicbrainz.NewHandlers(discovery.NewPublicSearch(mbClient, metadata))
	sourceQualityJudge := newSourceQualityJudge(cfg)
	discoveryConfig := discoveryServiceConfigFromEnv(os.Getenv)
	discoveryConfig.MusicCatalog = mbClient
	discoveryConfig.MetadataIndex = metadata
	discoveryConfig.SourceQualityJudge = sourceQualityJudge
	// AcousticBrainz candidate hints (issue #400): a pure read of the local
	// dump-loaded cache that attaches advisory ab_* metadata to discovery
	// candidates. Hint-only — it never blocks, rejects, reorders, or delays a
	// download, and a nil source is the documented off state.
	discoveryConfig.AcousticBrainzHints = analysisRepo
	discoveryConfig.TitleJudgeTimeout = cfg.SearchTitleModelTimeout
	if judge := discovery.NewDecisionTitleJudge(discovery.DecisionTitleJudgeConfig{
		Enabled: cfg.SearchTitleModelEnabled,
		BaseURL: cfg.SearchTitleModelBaseURL,
		Model:   cfg.SearchTitleModel,
		APIKey:  cfg.SearchTitleModelAPIKey,
	}); judge != nil {
		discoveryConfig.TitleJudge = judge
	}
	if redisCache != nil {
		discoveryConfig.TitleCache = redisCache.Interactive()
	}
	log.Info(ctx, "Initialized search title model", map[string]interface{}{
		"enabled": discoveryConfig.TitleJudge != nil,
		"model":   cfg.SearchTitleModel,
	})
	discoveryService := discovery.NewDefaultServiceWithConfig(discoveryConfig)
	researchRuntime, err := newResearchRuntime(cfg, database, discoveryService, appMetrics)
	if err != nil {
		log.Error(ctx, "Failed to initialize durable research", nil, err)
		return 1
	}
	// Start research worker only when both RESEARCH_ENABLED and RESEARCH_WORKER_ENABLED are true.
	// This ensures the worker respects the production configuration boundary.
	if shouldStartResearchWorker(cfg) {
		researchRuntime.worker.Start()
		log.Info(ctx, "Started durable research worker", map[string]interface{}{
			"research_enabled": cfg.ResearchEnabled,
			"worker_id":        cfg.ResearchWorkerID,
		})
	} else {
		log.Info(ctx, "Durable research worker disabled by configuration", map[string]interface{}{
			"research_enabled":        cfg.ResearchEnabled,
			"research_worker_enabled": cfg.ResearchWorkerEnabled,
		})
	}
	agentToolsHandler := newAgentToolsHandler(cfg, discoveryService)
	// AI assist is grounded against discovery/resolution; a nil client (unset or
	// disabled config) degrades to the disabled envelope without breaking search.
	assistClient := aiassist.NewClient(aiassist.Config{
		Enabled: cfg.AIAssistEnabled,
		BaseURL: cfg.AIAssistBaseURL,
		APIKey:  cfg.AIAssistAPIKey,
		Model:   cfg.AIAssistModel,
		Timeout: cfg.AIAssistTimeout,
	})
	assistService := discovery.NewAssistService(discovery.AssistConfig{
		Client:  assistClient,
		Search:  discoveryService,
		Timeout: cfg.AIAssistTimeout,
	})
	discoveryHandlers := discovery.NewHandlersWithAssistAndSelectionStore(discoveryService, assistService, sourceSelectionRepo)
	sourceSelectionHandlers := api.NewSourceSelectionHandlers(sourceSelectionRepo)
	log.Info(ctx, "Initialized discovery assist", map[string]interface{}{
		"ai_assist_enabled": assistClient != nil,
		"ai_assist_model":   cfg.AIAssistModel,
	})
	log.Info(ctx, "Initialized private agent research tools", map[string]interface{}{
		"agent_tools_enabled": agentToolsHandler != nil,
		"firecrawl_enabled":   agentToolsHandler != nil && cfg.FirecrawlAPIKey != "",
	})
	libraryHandlers := api.NewLibraryHandlers(trackRepo, libraryRepo)
	trackOverrideHandlers := api.NewTrackMetadataOverrideHandlers(metadataOverrideRepo, libraryRepo)
	// trackRepo wires the AcousticBrainz backfill into the analysis detail
	// response (issue #390): the handler resolves the track's recording MBID to
	// look up cached external reference values.
	analysisHandlers := api.NewAnalysisHandlersWithTrackRepo(analysisRepo, libraryRepo, trackRepo)
	playlistHandlers := api.NewPlaylistHandlersWithMetadataOverrides(playlistRepo, trackRepo, metadataOverrideRepo)
	mixPlanHandlers := api.NewMixPlanHandlers(mixPlanRepo)
	mixExchangeHandlers := api.NewMixExchangeHandlers(mixPlanRepo, db.NewMixExchangeRepository(database))
	playlistMixHandlers := api.NewPlaylistMixHandlers(playlistRepo, mixPlanRepo, cfg.EnablePlaylistMix)
	autoBlendHandlers := api.NewPlaylistAutoBlendHandlers(playlistRepo, mixPlanRepo, cfg.EnablePlaylistMix)
	smartReorderHandlers := api.NewPlaylistSmartReorderHandlers(playlistRepo, playlistRepo, mixPlanRepo, cfg.EnablePlaylistMix)
	nearbyTracksHandlers := api.NewNearbyTracksHandlers(libraryRepo, cfg.EnablePlaylistMix)

	// ListenBrainz similar-artist candidate expansion (issue #392), mirroring
	// the save-playlist-as-mix convention: always constructed, gated by
	// ENABLE_LISTENBRAINZ_MIX so a disabled handler answers 404 after auth.
	// The labs client targets the pinned algorithm; every upstream failure mode
	// degrades to empty expansion inside ExpansionService.
	expansionService := listenbrainz.NewExpansionService(listenbrainz.NewClient(), analysisRepo)
	listenBrainzHandlers := api.NewListenBrainzHandlers(expansionService, cfg.EnableListenBrainzMix)
	playEventHandlers := api.NewPlayEventHandlersWithMetadataOverrides(playEventRepo, trackRepo, metadataOverrideRepo)
	releaseRadarHandlers := newReleaseRadarHandlers(playEventRepo, libraryRepo, mbClient, database, metadata)
	weeklyHandlers := api.NewWeeklyHandlers(db.NewWeeklyRepository(database), mbClient)
	// libraryRepo supplies the harmonic nearby+affinity candidate read behind
	// ENABLE_HARMONIC_LINEUP (issue #401); with the flag off the lineup is
	// byte-identical to the themed lineup.
	djLineupHandlers := api.NewDJLineupHandlersWithHarmonicCandidates(djLineupRepo, djPinRepo, playEventRepo, libraryRepo, cfg.EnableHarmonicLineup)
	djPinHandlers := api.NewDJPinHandlers(djPinRepo, djLineupRepo)

	// Initialize storage client
	storageClient, err := storage.New(&storage.Config{
		Endpoint:       cfg.MinioEndpoint,
		PublicEndpoint: cfg.MinioPublicEndpoint,
		Region:         cfg.S3Region,
		AccessKey:      cfg.MinioAccessKey,
		SecretKey:      cfg.MinioSecretKey,
		Bucket:         cfg.MinioBucket,
		UseSSL:         cfg.MinioUseSSL,
	})
	if err != nil {
		log.Error(ctx, "Failed to initialize storage client", nil, err)
		return 1
	}
	log.Info(ctx, "Initialized storage client", map[string]interface{}{
		"endpoint":        cfg.MinioEndpoint,
		"public_endpoint": cfg.MinioPublicEndpoint,
		"bucket":          cfg.MinioBucket,
	})

	libraryUploadHandlers, closeLibraryUploads, err := newPrivateLibraryUploads(privateLibraryMode, database, trackRepo, storageClient)
	if err != nil {
		log.Error(ctx, "Failed to initialize private Library upload fixture", nil, err)
		return 1
	}
	defer closeLibraryUploads()

	// Initialize playback URL handlers. Normal audio bytes are served by object
	// storage/CDN through short-lived signed URLs; the backend does not register a
	// byte-proxy streaming route in the normal playback path.
	playbackHandlers := api.NewPlaybackHandlers(trackRepo, libraryRepo, storageClient)
	radioLibrary := libraryRepo
	var pinned *reccobeats.Catalog
	if cfg.RadioCatalogPath != "" {
		pinned, err = reccobeats.Load(cfg.RadioCatalogPath)
		if err != nil {
			log.Warn(ctx, "Radio snapshot unavailable", nil)
		} else {
			radioLibrary = libraryRepo.WithRadioCatalog(pinned)
		}
	}
	var enrichment *radioenrichment.Worker
	if cfg.RadioEnrichmentEnabled {
		enrichment = radioenrichment.New(database.DB, mbClient, pinned)
		radioLibrary = libraryRepo.WithRadioCatalog(enrichment)
	}
	lookupRecording := catalogLookup(mbClient.GetRecordingSource, discoveryService.FindRecordingSources)

	// Initialize WebSocket hub and handler
	wsHub := websocket.NewHub()
	go wsHub.Run()
	wsHandler := websocket.NewHandler(wsHub, authService)

	// Initialize matcher service. The Ollama disambiguator is optional and only
	// selects among MusicBrainz candidates; unavailable local providers fall back
	// to normal deterministic matching.
	metadataDisambiguator := matcher.NewOllamaDisambiguator(matcher.OllamaConfig{
		Enabled: cfg.MetadataLLMEnabled,
		BaseURL: cfg.MetadataLLMBaseURL,
		Model:   cfg.MetadataLLMModel,
		Timeout: cfg.MetadataLLMTimeout,
	})
	matcherService := matcher.NewMatcherWithDisambiguator(mbClient, metadataDisambiguator)
	log.Info(ctx, "Initialized metadata disambiguator", map[string]interface{}{
		"metadata_llm_enabled": metadataDisambiguator != nil,
		"metadata_llm_model":   cfg.MetadataLLMModel,
	})
	matcherHandlers := matcher.NewHandler(matcherService, trackRepo)
	serviceAnalyzerClient, err := analyzer.NewServiceClient(analyzer.ServiceConfig{
		Enabled:           cfg.AnalyzerEnabled,
		BaseURL:           cfg.AnalyzerBaseURL,
		AuthToken:         cfg.AnalyzerAuthToken,
		Timeout:           cfg.AnalyzerTimeout,
		SourceTimingProof: cfg.AnalyzerSourceTimingProof,
		Client:            fixtureAnalyzerHTTP,
	})
	if err != nil {
		log.Error(ctx, "Failed to initialize analyzer client", map[string]interface{}{
			"base_url": cfg.AnalyzerBaseURL,
		}, err)
		return 1
	}
	var analyzerClient analyzer.Client
	if serviceAnalyzerClient != nil {
		analyzerClient = serviceAnalyzerClient
	}
	playAlongHandlers, err := newPlayAlongHandlers(ctx, cfg, database, mbClient, serviceAnalyzerClient)
	if err != nil {
		log.Error(ctx, "Failed to initialize Play Along", nil, err)
		return 1
	}
	if playAlongHandlers != nil {
		defer playAlongHandlers.Close()
	}
	log.Info(ctx, "Initialized audio analyzer client", map[string]interface{}{
		"analyzer_enabled": analyzerClient != nil,
		"base_url":         cfg.AnalyzerBaseURL,
	})

	// Initialize job processor with matching integration
	jobProcessor := processor.New(&processor.ProcessorConfig{
		Matcher:                 matcherService,
		TrackRepo:               trackRepo,
		LibraryRepo:             libraryRepo,
		PlaylistRepo:            playlistRepo,
		ImportRepo:              playlistImportRepo,
		SourceRepo:              trackSourceRepo,
		PlaylistSourceRepo:      playlistSourceRepo,
		AnalysisRepo:            analysisRepo,
		AnalyzerClient:          analyzerClient,
		AnalysisConcurrency:     cfg.AnalyzerConcurrency,
		RequireAnalyzerIdentity: serviceAnalyzerClient != nil,
		Storage:                 storageClient,
	})
	// Preserve the operator's network opt-in. The preview stream itself is
	// never a source of full files or a second downloader for Radio.
	var acquireSong db.RadioAcquirer
	if discoveryPreview != nil && os.Getenv("DISCOVERY_PREVIEW_ON_DEMAND") == "true" {
		acquireSong = jobProcessor.AcquireRadio
	}
	radioPool := db.NewRadioPool(database, metadata, storageClient, lookupRecording, acquireSong)
	radioHandlers := api.NewRadioHandlers(radioLibrary.WithRadioArtistAlgorithm(listenbrainz.PinnedAlgorithm).WithRadioPool(radioPool), storageClient)
	stopAnalyzerMaintenance := func() {}
	if serviceAnalyzerClient != nil {
		maintenanceCtx, maintenanceCancel := context.WithCancel(context.Background())
		stopAnalyzerMaintenance = maintenanceCancel
		go runAnalyzerStartupMaintenance(maintenanceCtx, startupAnalyzerRetryInterval,
			func() error {
				report, err := reconcileAnalyzerVersion(maintenanceCtx, serviceAnalyzerClient, analysisRepo, trackRepo, jobProcessor)
				if err != nil {
					log.Error(ctx, "Public analyzer version reconciliation will retry", nil, err)
					return err
				}
				log.Info(ctx, "Public analyzer version reconciliation completed", map[string]interface{}{
					"analyzer":         report.Analyzer,
					"analyzer_version": report.AnalyzerVersion,
					"marked_stale":     report.MarkedStale,
					"batches":          report.Batches,
					"candidates":       report.Candidates,
					"queued":           report.Queued,
					"skipped":          report.Skipped,
					"failures":         report.Failures,
				})
				return nil
			},
			func() error {
				report, err := reconcilePrivateAnalyzerVersion(maintenanceCtx, serviceAnalyzerClient, analysisRepo)
				if err != nil {
					log.Error(ctx, "Private analyzer version reconciliation will retry", nil, err)
					return err
				}
				log.Info(ctx, "Private analyzer version reconciliation completed", map[string]interface{}{
					"analyzer":         report.Analyzer,
					"analyzer_version": report.AnalyzerVersion,
					"marked_stale":     report.MarkedStale,
				})
				return nil
			},
			func() {
				if _, err := jobProcessor.DrainPrivateImportAnalysis(maintenanceCtx); err != nil && maintenanceCtx.Err() == nil {
					log.Error(ctx, "Private import analysis drain will retry", nil, err)
				}
			},
		)
	}
	maintenanceHandlers := api.NewMaintenanceHandlers(trackRepo, jobProcessor, maintenanceConfig)

	// Optional on-demand stem separation. Only a worker pool that starts may
	// admit new requests. When stems are enabled, worker or stems queue startup
	// failures still leave existing publications readable.
	var stemsHandlers *api.StemsHandlers
	var stemsWorkers *stems.WorkerPool
	stemsRepo := db.NewTrackStemsRepository(database)
	switch {
	case !cfg.StemsEnabled:
		log.Info(ctx, "Stem separation disabled by configuration", nil)
	case !cfg.RedisEnabled:
		log.Info(ctx, "Stem separation trigger unavailable: the stems queue requires Redis", nil)
	default:
		// The service client is constructed at startup so a malformed
		// STEMS_BASE_URL surfaces here rather than on a user's first trigger. It
		// is also the seam the worker pool consumes.
		stemsServiceClient, stemsErr := stems.NewServiceClient(stems.ServiceConfig{
			Enabled:   cfg.StemsEnabled,
			BaseURL:   cfg.StemsBaseURL,
			AuthToken: cfg.StemsAuthToken,
			Timeout:   cfg.StemsTimeout,
		})
		switch {
		case stemsErr != nil:
			log.Error(ctx, "Stem separation unavailable: invalid worker configuration", map[string]interface{}{
				"base_url": cfg.StemsBaseURL,
			}, stemsErr)
		case stemsServiceClient == nil:
			log.Info(ctx, "Stem separation unavailable: worker client not configured", nil)
		default:
			// Do this before opening the queue or exposing trigger handlers. A
			// reachable but stale/misconfigured worker would otherwise accept jobs
			// whose artifact identity this server cannot safely persist.
			if healthErr := checkStemsStartup(ctx, stemsServiceClient); healthErr != nil {
				log.Error(ctx, "Stem separation unavailable: worker health check failed", map[string]interface{}{
					"base_url": cfg.StemsBaseURL,
				}, healthErr)
				break
			}
			stemsQueue, queueErr := stems.NewQueue(cfg.RedisURL, stems.QueueConfig{MaxDepth: cfg.StemsQueueMaxDepth})
			if queueErr != nil {
				log.Error(ctx, "Stem separation unavailable: queue could not be initialized", nil, queueErr)
				break
			}
			defer stemsQueue.Close()
			// The Postgres row is the durable authority for a separation, so a
			// restart reclaims requests abandoned mid-run instead of stranding
			// them. Start runs that reconciliation before the first worker
			// dequeues, and repeats it on a timer, because a row abandoned by
			// this process only becomes reclaimable once it has been untouched
			// long enough that no live worker can still own it.
			pool, poolErr := stems.NewWorkerPool(stemsQueue, stemsServiceClient, stemsRepo, stems.WorkerPoolConfig{
				Concurrency: cfg.StemsConcurrency,
				JobTimeout:  cfg.StemsTimeout,
				Tracks:      trackRepo,
			})
			if poolErr != nil {
				log.Error(ctx, "Stem separation unavailable: worker pool could not be initialized", nil, poolErr)
				break
			}
			stemsWorkers = pool
			stemsWorkers.Start(ctx)
			// Handlers go live only once something is consuming the queue.
			// Exposing the trigger without a consumer would accept work that
			// nothing can ever finish, which is worse than reporting 503.
			stemsHandlers = api.NewStemsHandlers(stemsRepo, stemsQueue, trackRepo, libraryRepo, storageClient)
			log.Info(ctx, "Initialized stem separation", map[string]interface{}{
				"base_url":        cfg.StemsBaseURL,
				"concurrency":     cfg.StemsConcurrency,
				"queue_max_depth": cfg.StemsQueueMaxDepth,
			})
		}
	}
	if cfg.StemsEnabled && stemsHandlers == nil {
		stemsHandlers = api.NewStemsHandlers(stemsRepo, nil, trackRepo, libraryRepo, storageClient)
	}

	// Initialize Redis-backed download and playback queue services only when enabled.
	var downloadService *download.Service
	var downloadHandlers *api.DownloadHandlers
	recordingAdd := &api.RecordingAddHandlers{Music: mbClient, Index: metadata, Uploads: discoveryService}
	var queueHandlers *queue.Handlers
	var playlistImportHandlers *api.PlaylistImportHandlers

	if cfg.RedisEnabled {
		sourceSelectionLifecycle := db.NewSourceSelectionDownloadLifecycle(database)
		sourceSelectionIngestion := db.NewSourceSelectionIngestion(database, sourceSelectionRepo)
		downloadService, err = download.NewService(&download.ServiceConfig{
			RedisURL:    cfg.RedisURL,
			WorkerCount: cfg.WorkerCount,
		}, jobProcessor.Process, sourceSelectionLifecycle)
		if err != nil {
			log.Error(ctx, "Failed to initialize download service", nil, err)
			return 1
		}
		queueService, err := queue.NewService(cfg.RedisURL)
		if err != nil {
			log.Error(ctx, "Failed to initialize queue service", nil, err)
			return 1
		}
		defer queueService.Close()
		// Recovery happens before workers start. It restores only durable,
		// nonterminal source-decision jobs from their persisted snapshots and is
		// idempotent when Redis already contains the same job ID.
		if recovered, err := sourceSelectionLifecycle.RecoverAndStart(ctx, downloadService, sourceSelectionPlaybackRecovery{service: queueService}, 0); err != nil {
			log.Error(ctx, "Failed to recover source-selection downloads", nil, err)
			return 1
		} else if recovered > 0 {
			log.Info(ctx, "Recovered source-selection downloads", map[string]interface{}{"jobs": recovered})
		}
		log.Info(ctx, "Started download service", map[string]interface{}{
			"workers": cfg.WorkerCount,
		})
		downloadHandlers = api.NewDownloadHandlers(downloadService, sourceSelectionIngestion)
		recordingAdd.Downloads, recordingAdd.Queue = sourceSelectionIngestion, downloadService
		ytdlpEnumerator := playlistimport.NewYTDLPEnumerator()
		playlistImportService := playlistimport.NewService(playlistimport.Config{
			Store:          playlistImportRepo,
			Playlists:      playlistRepo,
			Tracks:         trackSourceRepo,
			Library:        libraryRepo,
			Downloader:     downloadService,
			Selections:     sourceSelectionRepo,
			Ingestion:      sourceSelectionIngestion,
			Enumerator:     ytdlpEnumerator,
			SourceAdapter:  ytdlpEnumerator,
			SourceBindings: playlistSourceRepo,
		})
		playlistImportHandlers = api.NewPlaylistImportHandlers(playlistImportService)
		go playlistImportService.RunManualSync(ctx)

		queueHandlers = queue.NewHandlersWithPlaylistTargets(queueService, downloadService, analysisRepo, sourceSelectionRepo, database, playlistRepo, trackRepo)
	}

	var redisClient *redis.Client
	if redisCache != nil {
		redisClient = redisCache.Client()
	}

	// Initialize health checker
	healthChecker := health.NewChecker(&health.CheckerConfig{
		DB:    database.DB,
		Redis: redisClient,
		StorageCheck: func(ctx context.Context) error {
			return storageClient.Ping(ctx)
		},
		Version:   version,
		Commit:    os.Getenv("OMP_SOURCE_COMMIT"),
		StartedAt: processStarted,
		Timeout:   5 * time.Second,
	})
	healthHandler := health.NewHandler(healthChecker)

	jamHandlers, jamRepo := newJamHandlers(database, redisCache)
	if jamRepo != nil && downloadService != nil {
		jamRepo.Searcher = discoveryService
		jamRepo.Downloads = downloadService
	}
	stopJamCleanup := startJamCleanup(jamRepo)
	defer stopJamCleanup()

	// Create router with all handlers
	var artistPopularity *listenbrainz.PopularityService
	if redisCache != nil && cfg.ListenBrainzPopularityToken != "" {
		artistPopularity = listenbrainz.NewPopularityService(redisCache.Interactive(), cfg.ListenBrainzPopularityToken)
	}
	releaseOffers, offerErr := catalogOffers(os.Getenv)
	if offerErr != nil {
		log.Warn(ctx, "Catalog release search disabled", map[string]interface{}{"reason": offerErr.Error()})
	}
	catalogOptions := api.CatalogOptions{
		Repository: db.NewCatalogRepository(database), Objects: storageClient, Location: catalogZone,
		MetadataIndex:          metadata,
		TasteOnline:            discovery.NewTasteService(database, mbClient),
		SimilarArtistAlgorithm: listenbrainz.PinnedAlgorithm,
		Lookup:                 lookupRecording,
		LiveMusic:              mbClient.SearchMusic,
		Releases: &metadataindex.ReleaseReader{Index: metadata, Live: mbClient, Unreadable: func(err error) {
			log.Warn(ctx, "Stored release page unreadable; asking MusicBrainz", map[string]interface{}{"reason": err.Error()})
		}},
		Pool:            radioPool,
		AnalyzeKeptSong: jobProcessor.AnalyzeKeptSong,
		Offers:          releaseOffers,
	}
	if peers, accounts, err := catalogPeers(os.Getenv); err != nil {
		log.Warn(ctx, "Soulseek search disabled", map[string]interface{}{"reason": err.Error()})
	} else if peers != nil {
		catalogOptions.PeerAccounts = accounts
		catalogOptions.PeerSearch = peers.Search
	}
	catalogHandlers := api.NewCatalogHandlers(catalogOptions)
	warm := api.PresetWarm{Enqueue: radioPool.Warm, Record: catalogOptions.Repository.Record}
	weeklyHandlers.WarmPreset = warm
	releaseRadarHandlers.WarmPreset = warm
	router := api.NewRouterWithConfig(&api.RouterConfig{
		Telemetry:               telemetry,
		Logger:                  log,
		ResponseTransforms:      true,
		JamHandlers:             jamHandlers,
		ConnectHandlers:         newConnectHandlers(redisCache),
		AuthHandlers:            authHandlers,
		AuthService:             authService,
		SearchHandlers:          searchHandlers,
		MBClient:                mbClient,
		MetadataIndex:           metadata,
		MBHandlers:              mbHandlers,
		ArtistPopularity:        artistPopularity,
		LocalEnrichmentEnabled:  cfg.LocalEnrichmentEnabled,
		WSHandler:               wsHandler,
		MatcherHandlers:         matcherHandlers,
		LibraryHandlers:         libraryHandlers,
		LibraryUploadHandlers:   libraryUploadHandlers,
		TrackOverrideHandlers:   trackOverrideHandlers,
		AnalysisHandlers:        analysisHandlers,
		StemsHandlers:           stemsHandlers,
		PlayAlongHandlers:       playAlongHandlers,
		PlaybackHandlers:        playbackHandlers,
		RadioHandlers:           radioHandlers,
		QueueHandlers:           queueHandlers,
		DiscoveryHandlers:       discoveryHandlers,
		Catalog:                 catalogHandlers,
		RecordingAdd:            recordingAdd,
		Podcasts:                podcasts,
		RecordingSources:        discoveryService,
		DiscoveryPreview:        discoveryPreview,
		WeeklyHandlers:          weeklyHandlers,
		ReleaseRadarHandlers:    releaseRadarHandlers,
		AgentToolsHandler:       agentToolsHandler,
		PlaylistHandlers:        playlistHandlers,
		PlaylistImportHandlers:  playlistImportHandlers,
		PlaylistMixHandlers:     playlistMixHandlers,
		AutoBlendHandlers:       autoBlendHandlers,
		SmartReorderHandlers:    smartReorderHandlers,
		NearbyTracksHandlers:    nearbyTracksHandlers,
		ListenBrainzHandlers:    listenBrainzHandlers,
		MixPlanHandlers:         mixPlanHandlers,
		MixExchangeHandlers:     mixExchangeHandlers,
		DownloadHandlers:        downloadHandlers,
		SourceSelectionHandlers: sourceSelectionHandlers,
		MaintenanceHandlers:     maintenanceHandlers,
		PlayEventHandlers:       playEventHandlers,
		DJLineupHandlers:        djLineupHandlers,
		DJPinHandlers:           djPinHandlers,
		ResearchHandlers:        researchRuntime.handlers,
		HealthHandler:           healthHandler,
		Metrics:                 appMetrics,
		CORSAllowedOrigins:      cfg.CORSAllowedOrigins,
	})

	// Router owns the single request/recovery/logging chain and records both
	// OTel HTTP metrics and the existing Prometheus request aggregates.

	server := &http.Server{
		Addr:    cfg.ServerAddr,
		Handler: router,
	}

	stopRadio := radioPool.Start(ctx)
	defer stopRadio()
	stopEnrichment := func() {}
	if enrichment != nil {
		workerCtx, cancel := context.WithCancel(ctx)
		done := make(chan struct{})
		go func() { defer close(done); enrichment.Run(workerCtx) }()
		stopEnrichment = func() { cancel(); <-done }
		defer stopEnrichment()
		log.Info(ctx, "Background radio enrichment enabled", nil)
	}

	if podcasts != nil {
		feedCtx, stopFeeds := context.WithCancel(ctx)
		done := make(chan struct{})
		go func() { defer close(done); podcasts.Run(feedCtx, log) }()
		defer func() { stopFeeds(); <-done }()
	}

	romajiCtx, stopRomaji := context.WithCancel(ctx)
	defer stopRomaji()
	go indexer.Run(romajiCtx, db.NewRomajiRepository(database), log)

	// Graceful shutdown handling
	shutdownComplete := make(chan struct{})
	sigChan := make(chan os.Signal, 1)
	signal.Notify(sigChan, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(sigChan)
	abortSignalWait := make(chan struct{})
	defer close(abortSignalWait)
	go func() {
		defer close(shutdownComplete)
		var sig os.Signal
		select {
		case sig = <-sigChan:
		case <-abortSignalWait:
			return
		}

		log.Info(ctx, "Received shutdown signal", map[string]interface{}{
			"signal": sig.String(),
		})
		stopAnalyzerMaintenance()
		stopJamCleanup()
		stopEnrichment()

		// Stop accepting new requests
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()

		if err := server.Shutdown(shutdownCtx); err != nil {
			log.Error(ctx, "HTTP server shutdown error", nil, err)
			_ = server.Close()
		}
		stopRadio()
		if researchRuntime.worker != nil {
			researchShutdownCtx, researchShutdownCancel := context.WithTimeout(shutdownCtx, cfg.ResearchShutdownTimeout)
			if err := researchRuntime.worker.Stop(researchShutdownCtx); err != nil {
				log.Error(ctx, "Research worker shutdown error", nil, err)
			}
			researchShutdownCancel()
		}
		// Stop download workers (waits for current jobs to finish)
		if downloadService != nil {
			if err := downloadService.Stop(shutdownCtx); err != nil {
				log.Error(ctx, "Download service shutdown error", nil, err)
			}
		}
		// A separation in flight can legitimately outlive the shutdown budget.
		// Canceling it leaves its row in `separating`, which the next process's
		// recovery sweep reclaims, so a timeout here is not data loss.
		if stemsWorkers != nil {
			if err := stemsWorkers.Stop(shutdownCtx); err != nil {
				log.Error(ctx, "Stems worker pool shutdown error", nil, err)
			}
		}
		if err := jobProcessor.Shutdown(shutdownCtx); err != nil {
			log.Error(ctx, "Analysis worker shutdown error", nil, err)
		}

		log.Info(ctx, "Server shutdown complete", nil)
	}()

	log.Info(ctx, "Server starting", map[string]interface{}{
		"addr": cfg.ServerAddr,
	})

	serveErr := server.ListenAndServe()
	if serveErr != nil && serveErr != http.ErrServerClosed {
		log.Error(ctx, "Server failed to start", nil, serveErr)
		return 1
	}
	if serveErr == http.ErrServerClosed {
		<-shutdownComplete
	}
	return 0
}
