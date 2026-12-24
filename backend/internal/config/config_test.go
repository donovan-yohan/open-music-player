package config

import (
	"os"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
)

func TestLoadMaintenanceAuthorization(t *testing.T) {
	id := uuid.MustParse("53b676c8-7b11-4705-89a6-08dcebcbe674")
	for _, tc := range []struct {
		name, value string
		want        []uuid.UUID
		invalid     bool
	}{
		{"empty", "", nil, false},
		{"whitespace", "  \t", nil, false},
		{"one", id.String(), []uuid.UUID{id}, false},
		{"trim_and_dedupe", "  " + id.String() + ", " + strings.ToUpper(id.String()) + "  ", []uuid.UUID{id}, false},
		{"multiple", id.String() + ",32bf6be2-e5a5-490b-9364-32a119d3a85a", []uuid.UUID{id, uuid.MustParse("32bf6be2-e5a5-490b-9364-32a119d3a85a")}, false},
		{"malformed", "admin@example.test", nil, true},
		{"partial_valid", id.String() + ",not-a-uuid", nil, true},
		{"empty_entry", id.String() + ",," + id.String(), nil, true},
		{"trailing_comma", id.String() + ",", nil, true},
		{"nil_uuid", uuid.Nil.String(), nil, true},
		{"compact", strings.ReplaceAll(id.String(), "-", ""), nil, true},
		{"urn", "urn:uuid:" + id.String(), nil, true},
		{"braced", "{" + id.String() + "}", nil, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("MAINTENANCE_ADMIN_USER_IDS", tc.value)
			cfg := Load()
			err := cfg.ValidateMaintenance()
			if (err != nil) != tc.invalid {
				t.Fatalf("ValidateMaintenance error=%v, invalid=%v", err, tc.invalid)
			}
			if err != nil && !strings.Contains(err.Error(), "MAINTENANCE_ADMIN_USER_IDS") {
				t.Fatalf("configuration error does not name setting: %v", err)
			}
			if len(cfg.MaintenanceAdminUserIDs) != len(tc.want) {
				t.Fatalf("allowlist=%v, want %v", cfg.MaintenanceAdminUserIDs, tc.want)
			}
			for i := range tc.want {
				if cfg.MaintenanceAdminUserIDs[i] != tc.want[i] {
					t.Fatalf("allowlist=%v, want %v", cfg.MaintenanceAdminUserIDs, tc.want)
				}
			}
			// Validation must describe the loaded snapshot, not re-read the host.
			t.Setenv("MAINTENANCE_ADMIN_USER_IDS", "")
			if (cfg.ValidateMaintenance() != nil) != tc.invalid {
				t.Fatal("configuration validation changed after environment mutation")
			}
		})
	}
}

func TestLoadPreservesWorkerCountDefaults(t *testing.T) {
	t.Setenv("WORKER_COUNT", "")

	cfg := Load()
	if cfg.WorkerCount != 1 {
		t.Fatalf("WorkerCount = %d, want default 1", cfg.WorkerCount)
	}
}

func TestLoadAllowsExplicitZeroWorkerCount(t *testing.T) {
	t.Setenv("WORKER_COUNT", "0")

	cfg := Load()
	if cfg.WorkerCount != 0 {
		t.Fatalf("WorkerCount = %d, want explicit zero", cfg.WorkerCount)
	}
}

func TestLoadDefaultsMalformedWorkerCount(t *testing.T) {
	t.Setenv("WORKER_COUNT", "nope")

	cfg := Load()
	if cfg.WorkerCount != 1 {
		t.Fatalf("WorkerCount = %d, want default 1 for malformed WORKER_COUNT", cfg.WorkerCount)
	}
}

func TestLoadDefaultsMalformedRedisEnabledToTrue(t *testing.T) {
	t.Setenv("REDIS_ENABLED", "treu")

	cfg := Load()
	if !cfg.RedisEnabled {
		t.Fatal("RedisEnabled = false, want true for malformed REDIS_ENABLED")
	}
}

func TestLoadDefaultsCORSAllowedOriginsWhenUnset(t *testing.T) {
	withUnsetCORSAllowedOrigins(t)

	cfg := Load()
	if cfg.CORSAllowedOrigins != nil {
		t.Fatalf("CORSAllowedOrigins = %#v, want nil for router defaults", cfg.CORSAllowedOrigins)
	}
}

func TestLoadAllowsEmptyCORSAllowedOriginsToDisableHeaders(t *testing.T) {
	t.Setenv("OMP_CORS_ALLOWED_ORIGINS", "")

	cfg := Load()
	if cfg.CORSAllowedOrigins == nil || len(cfg.CORSAllowedOrigins) != 0 {
		t.Fatalf("CORSAllowedOrigins = %#v, want explicit empty slice", cfg.CORSAllowedOrigins)
	}
}

func TestLoadFallsBackToLegacyCORSAllowedOrigins(t *testing.T) {
	withUnsetEnv(t, "OMP_CORS_ALLOWED_ORIGINS")
	t.Setenv("CORS_ALLOWED_ORIGINS", "http://localhost:18145, https://app.example")

	cfg := Load()
	want := []string{"http://localhost:18145", "https://app.example"}
	if len(cfg.CORSAllowedOrigins) != len(want) {
		t.Fatalf("CORSAllowedOrigins = %#v, want %#v", cfg.CORSAllowedOrigins, want)
	}
	for i := range want {
		if cfg.CORSAllowedOrigins[i] != want[i] {
			t.Fatalf("CORSAllowedOrigins = %#v, want %#v", cfg.CORSAllowedOrigins, want)
		}
	}
}

func TestLoadAIAssistDisabledByDefault(t *testing.T) {
	for _, key := range []string{"AI_ASSIST_ENABLED", "AI_ASSIST_BASE_URL", "AI_ASSIST_API_KEY", "AI_ASSIST_MODEL", "AI_ASSIST_TIMEOUT_MS"} {
		withUnsetEnv(t, key)
	}
	cfg := Load()
	if cfg.AIAssistEnabled {
		t.Fatal("AIAssistEnabled = true with no config, want disabled")
	}
	if cfg.AIAssistTimeout != 8*time.Second {
		t.Fatalf("AIAssistTimeout = %s, want default 8s", cfg.AIAssistTimeout)
	}
}

func TestLoadAIAssistEnabledWhenFullyConfigured(t *testing.T) {
	withUnsetEnv(t, "AI_ASSIST_ENABLED")
	t.Setenv("AI_ASSIST_BASE_URL", "https://api.example/v1")
	t.Setenv("AI_ASSIST_API_KEY", "sk-secret")
	t.Setenv("AI_ASSIST_MODEL", "test-model")
	t.Setenv("AI_ASSIST_TIMEOUT_MS", "1500")

	cfg := Load()
	if !cfg.AIAssistEnabled {
		t.Fatal("AIAssistEnabled = false with full config, want enabled")
	}
	if cfg.AIAssistBaseURL != "https://api.example/v1" || cfg.AIAssistModel != "test-model" {
		t.Fatalf("AI assist config not loaded: %#v", cfg.AIAssistBaseURL)
	}
	if cfg.AIAssistTimeout != 1500*time.Millisecond {
		t.Fatalf("AIAssistTimeout = %s, want 1500ms", cfg.AIAssistTimeout)
	}
}

func TestLoadAIAssistStaysDisabledWhenPartiallyConfigured(t *testing.T) {
	withUnsetEnv(t, "AI_ASSIST_ENABLED")
	withUnsetEnv(t, "AI_ASSIST_MODEL")
	t.Setenv("AI_ASSIST_BASE_URL", "https://api.example/v1")
	t.Setenv("AI_ASSIST_API_KEY", "sk-secret")

	cfg := Load()
	if cfg.AIAssistEnabled {
		t.Fatal("AIAssistEnabled = true with missing model, want disabled")
	}
}

func TestLoadAIAssistRespectsExplicitDisable(t *testing.T) {
	t.Setenv("AI_ASSIST_ENABLED", "false")
	t.Setenv("AI_ASSIST_BASE_URL", "https://api.example/v1")
	t.Setenv("AI_ASSIST_API_KEY", "sk-secret")
	t.Setenv("AI_ASSIST_MODEL", "test-model")

	cfg := Load()
	if cfg.AIAssistEnabled {
		t.Fatal("AIAssistEnabled = true despite AI_ASSIST_ENABLED=false")
	}
}

func TestLoadAIAssistDefaultsMalformedTimeout(t *testing.T) {
	t.Setenv("AI_ASSIST_TIMEOUT_MS", "nope")
	cfg := Load()
	if cfg.AIAssistTimeout != 8*time.Second {
		t.Fatalf("AIAssistTimeout = %s, want default 8s for malformed value", cfg.AIAssistTimeout)
	}
}

func TestLoadAgentResearchToolsKeepsGatewayDisabledWithoutServiceToken(t *testing.T) {
	withUnsetEnv(t, "OMP_AGENT_SERVICE_TOKEN")
	t.Setenv("FIRECRAWL_API_KEY", "firecrawl-secret")

	cfg := Load()
	if cfg.AgentServiceToken != "" {
		t.Fatal("AgentServiceToken should be empty when unset")
	}
	if cfg.FirecrawlAPIKey != "firecrawl-secret" {
		t.Fatal("FirecrawlAPIKey was not loaded")
	}
}

func TestLoadAgentResearchToolsLoadsIndependentSecrets(t *testing.T) {
	t.Setenv("OMP_AGENT_SERVICE_TOKEN", "service-secret")
	t.Setenv("FIRECRAWL_API_KEY", "firecrawl-secret")

	cfg := Load()
	if cfg.AgentServiceToken != "service-secret" || cfg.FirecrawlAPIKey != "firecrawl-secret" {
		t.Fatalf("agent tool config not loaded")
	}
}

func TestLoadMetadataLLMDisabledByDefault(t *testing.T) {
	for _, key := range []string{"METADATA_LLM_ENABLED", "METADATA_LLM_BASE_URL", "METADATA_LLM_MODEL", "METADATA_LLM_TIMEOUT_MS", "OLLAMA_BASE_URL", "OLLAMA_MODEL"} {
		withUnsetEnv(t, key)
	}
	cfg := Load()
	if cfg.MetadataLLMEnabled {
		t.Fatal("MetadataLLMEnabled = true with no config, want disabled")
	}
	if cfg.MetadataLLMBaseURL != "http://localhost:11434" {
		t.Fatalf("MetadataLLMBaseURL = %q, want local Ollama default", cfg.MetadataLLMBaseURL)
	}
	if cfg.MetadataLLMTimeout != 5*time.Second {
		t.Fatalf("MetadataLLMTimeout = %s, want default 5s", cfg.MetadataLLMTimeout)
	}
}

func TestLoadMetadataLLMExplicitEnable(t *testing.T) {
	t.Setenv("METADATA_LLM_ENABLED", "true")
	t.Setenv("METADATA_LLM_BASE_URL", "http://ollama.example:11434")
	t.Setenv("METADATA_LLM_MODEL", "llama3.1")
	t.Setenv("METADATA_LLM_TIMEOUT_MS", "1200")

	cfg := Load()
	if !cfg.MetadataLLMEnabled {
		t.Fatal("MetadataLLMEnabled = false despite explicit enable")
	}
	if cfg.MetadataLLMBaseURL != "http://ollama.example:11434" || cfg.MetadataLLMModel != "llama3.1" {
		t.Fatalf("metadata LLM config not loaded: base=%q model=%q", cfg.MetadataLLMBaseURL, cfg.MetadataLLMModel)
	}
	if cfg.MetadataLLMTimeout != 1200*time.Millisecond {
		t.Fatalf("MetadataLLMTimeout = %s, want 1200ms", cfg.MetadataLLMTimeout)
	}
}

func TestLoadSearchTitleModel(t *testing.T) {
	for _, name := range []string{"ENABLED", "BASE_URL", "API_KEY", "TIMEOUT_MS"} {
		t.Setenv("SEARCH_TITLE_MODEL_"+name, "")
	}
	t.Setenv("SEARCH_TITLE_MODEL", "")
	cfg := Load()
	if cfg.SearchTitleModelEnabled || cfg.SearchTitleModelBaseURL != "https://api.commandcode.ai/provider/v1" ||
		cfg.SearchTitleModel != "typesafe/jev" || cfg.SearchTitleModelTimeout != 900*time.Millisecond {
		t.Fatalf("unexpected defaults: enabled=%v base=%q model=%q timeout=%s", cfg.SearchTitleModelEnabled, cfg.SearchTitleModelBaseURL, cfg.SearchTitleModel, cfg.SearchTitleModelTimeout)
	}
	t.Setenv("SEARCH_TITLE_MODEL_ENABLED", "true")
	t.Setenv("SEARCH_TITLE_MODEL", "subquadratic/subq-snap-1.3")
	t.Setenv("SEARCH_TITLE_MODEL_API_KEY", " fixture ")
	cfg = Load()
	if !cfg.SearchTitleModelEnabled || cfg.SearchTitleModel != "subquadratic/subq-snap-1.3" || cfg.SearchTitleModelAPIKey != "fixture" {
		t.Fatal("explicit search title model settings were not loaded")
	}
}

func TestLoadSourceQualityLLMDisabledByDefault(t *testing.T) {
	withUnsetSourceQualityLLMEnv(t)

	cfg := Load()
	if cfg.SourceQualityLLMEnabled {
		t.Fatal("SourceQualityLLMEnabled = true with no config, want disabled")
	}
	if cfg.SourceQualityLLMBaseURL != "http://localhost:11434" {
		t.Fatalf("SourceQualityLLMBaseURL = %q, want local Ollama default", cfg.SourceQualityLLMBaseURL)
	}
	if cfg.SourceQualityLLMModel != "source-quality-judge" {
		t.Fatalf("SourceQualityLLMModel = %q, want source-quality-judge", cfg.SourceQualityLLMModel)
	}
	if cfg.SourceQualityLLMTimeout != 1500*time.Millisecond {
		t.Fatalf("SourceQualityLLMTimeout = %s, want default 1500ms", cfg.SourceQualityLLMTimeout)
	}
	if cfg.SourceQualityLLMAPIKey != "" {
		t.Fatal("SourceQualityLLMAPIKey should be empty when OLLAMA_API_KEY is unset")
	}
}

func TestLoadSourceQualityLLMUsesExplicitValuesAndCarriesOptionalAPIKey(t *testing.T) {
	withUnsetSourceQualityLLMEnv(t)
	t.Setenv("SOURCE_QUALITY_LLM_ENABLED", "true")
	t.Setenv("SOURCE_QUALITY_LLM_BASE_URL", "http://source-quality.example:11434")
	t.Setenv("SOURCE_QUALITY_LLM_MODEL", "quality-model")
	t.Setenv("SOURCE_QUALITY_LLM_TIMEOUT_MS", "1200")
	t.Setenv("OLLAMA_API_KEY", "source-quality-secret")

	cfg := Load()
	if !cfg.SourceQualityLLMEnabled {
		t.Fatal("SourceQualityLLMEnabled = false despite explicit enable")
	}
	if cfg.SourceQualityLLMBaseURL != "http://source-quality.example:11434" || cfg.SourceQualityLLMModel != "quality-model" {
		t.Fatalf("source-quality LLM config not loaded: base=%q model=%q", cfg.SourceQualityLLMBaseURL, cfg.SourceQualityLLMModel)
	}
	if cfg.SourceQualityLLMTimeout != 1200*time.Millisecond {
		t.Fatalf("SourceQualityLLMTimeout = %s, want 1200ms", cfg.SourceQualityLLMTimeout)
	}
	if cfg.SourceQualityLLMAPIKey == "" {
		t.Fatal("optional Ollama API key was not retained")
	}
}

func TestLoadSourceQualityLLMFallsBackToOllamaValues(t *testing.T) {
	withUnsetSourceQualityLLMEnv(t)
	t.Setenv("OLLAMA_BASE_URL", "http://ollama.example:11434")
	t.Setenv("OLLAMA_MODEL", "shared-ollama-model")

	cfg := Load()
	if cfg.SourceQualityLLMBaseURL != "http://ollama.example:11434" {
		t.Fatalf("SourceQualityLLMBaseURL = %q, want OLLAMA_BASE_URL fallback", cfg.SourceQualityLLMBaseURL)
	}
	if cfg.SourceQualityLLMModel != "shared-ollama-model" {
		t.Fatalf("SourceQualityLLMModel = %q, want OLLAMA_MODEL fallback", cfg.SourceQualityLLMModel)
	}
}

func TestLoadSourceQualityLLMDefaultsInvalidTimeout(t *testing.T) {
	for _, value := range []string{"nope", "0", "-1"} {
		t.Run(value, func(t *testing.T) {
			withUnsetSourceQualityLLMEnv(t)
			t.Setenv("SOURCE_QUALITY_LLM_TIMEOUT_MS", value)

			cfg := Load()
			if cfg.SourceQualityLLMTimeout != 1500*time.Millisecond {
				t.Fatalf("SourceQualityLLMTimeout = %s, want default 1500ms for %q", cfg.SourceQualityLLMTimeout, value)
			}
		})
	}
}

func TestLoadAnalyzerDisabledByDefault(t *testing.T) {
	for _, key := range []string{"ANALYZER_ENABLED", "ANALYZER_BASE_URL", "ANALYZER_AUTH_TOKEN", "ANALYZER_TIMEOUT_MS", "ANALYZER_CONCURRENCY", "ANALYZER_SOURCE_TIMING_PROOF"} {
		withUnsetEnv(t, key)
	}
	cfg := Load()
	if cfg.AnalyzerEnabled {
		t.Fatal("AnalyzerEnabled = true with no config, want disabled")
	}
	if cfg.AnalyzerSourceTimingProof {
		t.Fatal("source timing proof must be opt-in")
	}
	if cfg.AnalyzerTimeout != 90*time.Second {
		t.Fatalf("AnalyzerTimeout = %s, want default 90s", cfg.AnalyzerTimeout)
	}
	if cfg.AnalyzerConcurrency != 1 {
		t.Fatalf("AnalyzerConcurrency = %d, want default 1", cfg.AnalyzerConcurrency)
	}
}

func TestRadioEnrichmentIsOptIn(t *testing.T) {
	withUnsetEnv(t, "RADIO_ENRICHMENT_ENABLED")
	t.Setenv("RADIO_CATALOG_PATH", "/catalog/recordings.json")
	if Load().RadioEnrichmentEnabled {
		t.Fatal("a local file does not grant network access")
	}
	for _, value := range []string{"", "false", "invalid", "true"} {
		t.Setenv("RADIO_ENRICHMENT_ENABLED", value)
		if Load().RadioEnrichmentEnabled != (value == "true") {
			t.Fatalf("unexpected opt-in for %q", value)
		}
	}
}

func TestRadioCatalogIsOptIn(t *testing.T) {
	withUnsetEnv(t, "RADIO_CATALOG_PATH")
	if Load().RadioCatalogPath != "" {
		t.Fatal("unexpected default radio catalog")
	}
	t.Setenv("RADIO_CATALOG_PATH", "  /catalog/recordings.json ")
	if got := Load().RadioCatalogPath; got != "/catalog/recordings.json" {
		t.Fatalf("catalog path = %q", got)
	}
}

func TestLoadAnalyzerEnabledWhenBaseURLConfigured(t *testing.T) {
	withUnsetEnv(t, "ANALYZER_ENABLED")
	t.Setenv("ANALYZER_BASE_URL", "http://analyzer.local:18190")
	t.Setenv("ANALYZER_AUTH_TOKEN", "secret-token")
	t.Setenv("ANALYZER_TIMEOUT_MS", "2500")
	t.Setenv("ANALYZER_CONCURRENCY", "3")
	t.Setenv("ANALYZER_SOURCE_TIMING_PROOF", "true")

	cfg := Load()
	if !cfg.AnalyzerSourceTimingProof {
		t.Fatal("explicit source timing proof opt-in was ignored")
	}
	if !cfg.AnalyzerEnabled {
		t.Fatal("AnalyzerEnabled = false with base URL, want enabled")
	}
	if cfg.AnalyzerBaseURL != "http://analyzer.local:18190" || cfg.AnalyzerAuthToken != "secret-token" {
		t.Fatalf("analyzer config not loaded: base=%q token=%q", cfg.AnalyzerBaseURL, cfg.AnalyzerAuthToken)
	}
	if cfg.AnalyzerTimeout != 2500*time.Millisecond {
		t.Fatalf("AnalyzerTimeout = %s, want 2500ms", cfg.AnalyzerTimeout)
	}
	if cfg.AnalyzerConcurrency != 3 {
		t.Fatalf("AnalyzerConcurrency = %d, want 3", cfg.AnalyzerConcurrency)
	}
}

func TestLoadClampsAnalyzerConcurrency(t *testing.T) {
	t.Setenv("ANALYZER_CONCURRENCY", "99")

	cfg := Load()

	if cfg.AnalyzerConcurrency != 4 {
		t.Fatalf("AnalyzerConcurrency = %d, want cap 4", cfg.AnalyzerConcurrency)
	}
}

func TestLoadAnalyzerRespectsExplicitDisable(t *testing.T) {
	t.Setenv("ANALYZER_ENABLED", "false")
	t.Setenv("ANALYZER_BASE_URL", "http://analyzer.local:18190")

	cfg := Load()
	if cfg.AnalyzerEnabled {
		t.Fatal("AnalyzerEnabled = true despite ANALYZER_ENABLED=false")
	}
}

func TestLoadStemsDisabledByDefault(t *testing.T) {
	for _, key := range []string{"STEMS_ENABLED", "STEMS_BASE_URL", "STEMS_AUTH_TOKEN", "STEMS_TIMEOUT_MS", "STEMS_CONCURRENCY", "STEMS_QUEUE_MAX_DEPTH"} {
		withUnsetEnv(t, key)
	}
	cfg := Load()
	if cfg.StemsEnabled {
		t.Fatal("StemsEnabled = true with no config, want disabled")
	}
	if cfg.StemsTimeout != 1800*time.Second {
		t.Fatalf("StemsTimeout = %s, want default 1800000ms", cfg.StemsTimeout)
	}
	if cfg.StemsConcurrency != 1 {
		t.Fatalf("StemsConcurrency = %d, want default 1", cfg.StemsConcurrency)
	}
	if cfg.StemsQueueMaxDepth != 32 {
		t.Fatalf("StemsQueueMaxDepth = %d, want default 32", cfg.StemsQueueMaxDepth)
	}
}

func TestLoadStemsEnabledWhenBaseURLConfigured(t *testing.T) {
	withUnsetEnv(t, "STEMS_ENABLED")
	t.Setenv("STEMS_BASE_URL", "http://stems.local:18290")
	t.Setenv("STEMS_AUTH_TOKEN", "stems-token")
	t.Setenv("STEMS_TIMEOUT_MS", "600000")
	t.Setenv("STEMS_CONCURRENCY", "2")
	t.Setenv("STEMS_QUEUE_MAX_DEPTH", "8")

	cfg := Load()
	if !cfg.StemsEnabled {
		t.Fatal("StemsEnabled = false with base URL, want enabled")
	}
	if cfg.StemsBaseURL != "http://stems.local:18290" || cfg.StemsAuthToken != "stems-token" {
		t.Fatalf("stems config not loaded: base=%q token=%q", cfg.StemsBaseURL, cfg.StemsAuthToken)
	}
	if cfg.StemsTimeout != 600*time.Second {
		t.Fatalf("StemsTimeout = %s, want 600000ms", cfg.StemsTimeout)
	}
	if cfg.StemsConcurrency != 2 {
		t.Fatalf("StemsConcurrency = %d, want 2", cfg.StemsConcurrency)
	}
	if cfg.StemsQueueMaxDepth != 8 {
		t.Fatalf("StemsQueueMaxDepth = %d, want 8", cfg.StemsQueueMaxDepth)
	}
}

func TestLoadClampsStemsConcurrency(t *testing.T) {
	// The cap is load-bearing on the low-memory host: htdemucs peaks at several
	// GB RSS, so concurrency must never follow an operator typo upward.
	t.Setenv("STEMS_CONCURRENCY", "16")

	cfg := Load()
	if cfg.StemsConcurrency != 2 {
		t.Fatalf("StemsConcurrency = %d, want cap 2", cfg.StemsConcurrency)
	}
}

func TestLoadStemsRespectsExplicitDisable(t *testing.T) {
	t.Setenv("STEMS_ENABLED", "false")
	t.Setenv("STEMS_BASE_URL", "http://stems.local:18290")

	cfg := Load()
	if cfg.StemsEnabled {
		t.Fatal("StemsEnabled = true despite STEMS_ENABLED=false")
	}
}

func TestLoadResearchDisabledByDefaultWithBoundedLifecycleDefaults(t *testing.T) {
	withUnsetResearchEnv(t)

	cfg := Load()
	if cfg.ResearchEnabled {
		t.Fatal("ResearchEnabled = true by default")
	}
	if cfg.ResearchDeepAgentEnabled || cfg.ResearchDeepAgentDarkLaunchEnabled || cfg.ResearchDeepAgentSurfaceRevisions || cfg.ResearchDeepAgentCohortBPS != 0 || cfg.ResearchDeepAgentWebEnabled {
		t.Fatalf("unsafe deep-agent rollout defaults: %#v", cfg)
	}
	if err := cfg.ValidateResearchRollout(); err != nil {
		t.Fatalf("default rollout validation = %v", err)
	}
	if !cfg.ResearchWorkerEnabled {
		t.Fatal("ResearchWorkerEnabled = false; disabled research jobs need the worker to record model-disabled degradation")
	}
	if cfg.ResearchCommand != "" || len(cfg.ResearchCommandArgs) != 0 {
		t.Fatalf("research command = %q %#v, want unset", cfg.ResearchCommand, cfg.ResearchCommandArgs)
	}
	if cfg.ResearchMaxAttempts != 3 || cfg.ResearchDailyLimit != 10 || cfg.ResearchMaxConcurrentPerUser != 1 {
		t.Fatalf("research policy defaults = attempts:%d daily:%d concurrency:%d", cfg.ResearchMaxAttempts, cfg.ResearchDailyLimit, cfg.ResearchMaxConcurrentPerUser)
	}
	if cfg.ResearchPollInterval != time.Second || cfg.ResearchLeaseDuration != 30*time.Second || cfg.ResearchRenewInterval != 10*time.Second || cfg.ResearchRunTimeout != 2*time.Minute || cfg.ResearchShutdownTimeout != 30*time.Second {
		t.Fatalf("research lifecycle defaults = poll:%s lease:%s renew:%s run:%s shutdown:%s", cfg.ResearchPollInterval, cfg.ResearchLeaseDuration, cfg.ResearchRenewInterval, cfg.ResearchRunTimeout, cfg.ResearchShutdownTimeout)
	}
	if cfg.ResearchMaxToolCalls != 8 || cfg.ResearchMaxModelCalls != 10 || cfg.ResearchWallClock != 180*time.Second || cfg.ResearchMaxRequestBytes != 48*1024 || cfg.ResearchMaxResponseBytes != 64*1024 {
		t.Fatalf("research budget defaults = tool:%d model:%d wall:%s request:%d response:%d", cfg.ResearchMaxToolCalls, cfg.ResearchMaxModelCalls, cfg.ResearchWallClock, cfg.ResearchMaxRequestBytes, cfg.ResearchMaxResponseBytes)
	}
}

func TestLoadResearchUsesExactWorkerModelEnvironmentAndBoundsValues(t *testing.T) {
	withUnsetResearchEnv(t)
	t.Setenv("RESEARCH_ENABLED", "true")
	t.Setenv("RESEARCH_COMMAND", "candidate-assembly-worker")
	t.Setenv("RESEARCH_COMMAND_ARGS", `["--safe-mode","--once"]`)
	t.Setenv("RESEARCH_WORKER_ID", "research-test")
	t.Setenv("AGENT_SEARCH_BASE_URL", "https://models.example/v1")
	t.Setenv("AGENT_SEARCH_API_KEY", "model-only-secret")
	t.Setenv("AGENT_SEARCH_MODEL", "candidate-judge")
	t.Setenv("AGENT_SEARCH_TIMEOUT_S", "7.5")
	t.Setenv("AGENT_SEARCH_RUN_TIMEOUT_S", "120")
	t.Setenv("RESEARCH_DIRECT_JUDGE_ENABLED", "false")
	t.Setenv("RESEARCH_DEEP_AGENT_ENABLED", "true")
	t.Setenv("RESEARCH_DEEP_AGENT_DARK_LAUNCH_ENABLED", "true")
	t.Setenv("RESEARCH_DEEP_AGENT_COHORT_BPS", "250")
	t.Setenv("RESEARCH_MAX_TOOL_CALLS", "99")
	t.Setenv("RESEARCH_WALL_CLOCK_MS", "999999")
	t.Setenv("RESEARCH_LEASE_DURATION_MS", "2000")
	t.Setenv("RESEARCH_RENEW_INTERVAL_MS", "9999")
	t.Setenv("RESEARCH_SHUTDOWN_TIMEOUT_MS", "99999")

	cfg := Load()
	if !cfg.ResearchEnabled || cfg.ResearchCommand != "candidate-assembly-worker" || len(cfg.ResearchCommandArgs) != 2 || cfg.ResearchCommandArgs[1] != "--once" {
		t.Fatalf("research command config = %#v", cfg)
	}
	if cfg.ResearchModelTimeout != 7500*time.Millisecond || cfg.ResearchModelRunTimeout != 2*time.Minute {
		t.Fatalf("research model timeouts = %s/%s", cfg.ResearchModelTimeout, cfg.ResearchModelRunTimeout)
	}
	if cfg.ResearchDirectJudgeEnabled || !cfg.ResearchDeepAgentEnabled || !cfg.ResearchDeepAgentDarkLaunchEnabled || cfg.ResearchDeepAgentCohortBPS != 250 || cfg.ResearchMaxToolCalls != 32 || cfg.ResearchWallClock != 5*time.Minute {
		t.Fatalf("research stages/budgets = direct:%t deep:%t tool:%d wall:%s", cfg.ResearchDirectJudgeEnabled, cfg.ResearchDeepAgentEnabled, cfg.ResearchMaxToolCalls, cfg.ResearchWallClock)
	}
	if cfg.ResearchLeaseDuration != 2*time.Second || cfg.ResearchRenewInterval >= cfg.ResearchLeaseDuration || cfg.ResearchShutdownTimeout != 30*time.Second {
		t.Fatalf("research lifecycle bounds = lease:%s renew:%s shutdown:%s", cfg.ResearchLeaseDuration, cfg.ResearchRenewInterval, cfg.ResearchShutdownTimeout)
	}
	environment := cfg.ResearchChildEnvironment()
	if environment["AGENT_SEARCH_BASE_URL"] != "https://models.example/v1" || environment["AGENT_SEARCH_API_KEY"] != "model-only-secret" || environment["AGENT_SEARCH_MODEL"] != "candidate-judge" || environment["AGENT_SEARCH_TIMEOUT_S"] != "7.5" || environment["AGENT_SEARCH_RUN_TIMEOUT_S"] != "120" || environment["OMP_CANDIDATE_WORKER_LIVE"] != "1" {
		t.Fatalf("research child environment = %#v", environment)
	}
	for _, forbidden := range []string{"JWT_SECRET", "DB_PASSWORD", "OMP_AGENT_SERVICE_TOKEN", "FIRECRAWL_API_KEY", "REDIS_URL", "RESEARCH_DEEP_AGENT_WEB_ENABLED"} {
		if _, ok := environment[forbidden]; ok {
			t.Fatalf("research child environment leaked %s", forbidden)
		}
	}
}

func TestValidateResearchRolloutRejectsUnsafeCombinations(t *testing.T) {
	for _, test := range []struct {
		name string
		cfg  Config
	}{
		{name: "cohort below range", cfg: Config{ResearchDeepAgentCohortBPS: -1}},
		{name: "cohort above range", cfg: Config{ResearchDeepAgentCohortBPS: 10001}},
		{name: "deep without dark launch", cfg: Config{ResearchEnabled: true, ResearchDeepAgentEnabled: true}},
		{name: "dark launch without global enablement", cfg: Config{ResearchDeepAgentEnabled: true, ResearchDeepAgentDarkLaunchEnabled: true}},
		{name: "cohort without enabled dark launch", cfg: Config{ResearchDeepAgentCohortBPS: 1}},
		{name: "surface without agent", cfg: Config{ResearchDeepAgentSurfaceRevisions: true, ResearchDeepAgentDarkLaunchEnabled: true}},
		{name: "surface without dark launch", cfg: Config{ResearchDeepAgentEnabled: true, ResearchDeepAgentSurfaceRevisions: true}},
		{name: "web is eval-only", cfg: Config{ResearchEnabled: true, ResearchDeepAgentEnabled: true, ResearchDeepAgentDarkLaunchEnabled: true, ResearchDeepAgentWebEnabled: true, FirecrawlAPIKey: "configured"}},
	} {
		t.Run(test.name, func(t *testing.T) {
			if err := test.cfg.ValidateResearchRollout(); err == nil {
				t.Fatal("ValidateResearchRollout() = nil, want error")
			}
		})
	}
}

func TestValidateResearchRolloutAllowsExplicitDarkLaunch(t *testing.T) {
	cfg := Config{
		ResearchEnabled:                    true,
		ResearchDeepAgentEnabled:           true,
		ResearchDeepAgentDarkLaunchEnabled: true,
		ResearchDeepAgentSurfaceRevisions:  true,
		ResearchDeepAgentCohortBPS:         100,
	}
	if err := cfg.ValidateResearchRollout(); err != nil {
		t.Fatalf("ValidateResearchRollout() = %v", err)
	}
}

func TestLoadResearchRolloutPreservesInvalidCohortForValidation(t *testing.T) {
	withUnsetResearchEnv(t)
	t.Setenv("RESEARCH_DEEP_AGENT_COHORT_BPS", "not-a-number")

	cfg := Load()
	if cfg.ResearchDeepAgentCohortBPS != -1 {
		t.Fatalf("ResearchDeepAgentCohortBPS = %d, want invalid sentinel", cfg.ResearchDeepAgentCohortBPS)
	}
	if err := cfg.ValidateResearchRollout(); err == nil {
		t.Fatal("ValidateResearchRollout() = nil for malformed cohort")
	}
}

func withUnsetCORSAllowedOrigins(t *testing.T) {
	t.Helper()
	withUnsetEnv(t, "OMP_CORS_ALLOWED_ORIGINS")
	withUnsetEnv(t, "CORS_ALLOWED_ORIGINS")
}

func withUnsetSourceQualityLLMEnv(t *testing.T) {
	t.Helper()
	for _, key := range []string{
		"SOURCE_QUALITY_LLM_ENABLED",
		"SOURCE_QUALITY_LLM_BASE_URL",
		"SOURCE_QUALITY_LLM_MODEL",
		"SOURCE_QUALITY_LLM_TIMEOUT_MS",
		"OLLAMA_BASE_URL",
		"OLLAMA_MODEL",
		"OLLAMA_API_KEY",
	} {
		withUnsetEnv(t, key)
	}
}

func withUnsetResearchEnv(t *testing.T) {
	t.Helper()
	for _, key := range []string{
		"RESEARCH_ENABLED", "RESEARCH_WORKER_ENABLED", "RESEARCH_COMMAND", "RESEARCH_COMMAND_ARGS", "RESEARCH_WORKER_ID", "RESEARCH_MAX_ATTEMPTS",
		"AGENT_SEARCH_BASE_URL", "AGENT_SEARCH_API_KEY", "AGENT_SEARCH_MODEL", "AGENT_SEARCH_TIMEOUT_S", "AGENT_SEARCH_RUN_TIMEOUT_S",
		"RESEARCH_DIRECT_JUDGE_ENABLED", "RESEARCH_DEEP_AGENT_ENABLED", "RESEARCH_DEEP_AGENT_DARK_LAUNCH_ENABLED", "RESEARCH_DEEP_AGENT_SURFACE_REVISIONS", "RESEARCH_DEEP_AGENT_COHORT_BPS", "RESEARCH_DEEP_AGENT_WEB_ENABLED", "RESEARCH_MAX_TOOL_CALLS", "RESEARCH_MAX_MODEL_CALLS", "RESEARCH_RECURSION_LIMIT", "RESEARCH_MAX_CANDIDATES_IN", "RESEARCH_MAX_RECOMMENDATIONS", "RESEARCH_WALL_CLOCK_MS", "RESEARCH_MAX_REQUEST_BYTES", "RESEARCH_MAX_RESPONSE_BYTES", "RESEARCH_MAX_TOKENS",
		"RESEARCH_DAILY_UNITS_PER_ATTEMPT", "RESEARCH_DAILY_LIMIT", "RESEARCH_MAX_CONCURRENT_PER_USER", "RESEARCH_POLL_INTERVAL_MS", "RESEARCH_LEASE_DURATION_MS", "RESEARCH_RENEW_INTERVAL_MS", "RESEARCH_RUN_TIMEOUT_MS", "RESEARCH_CANCEL_GRACE_MS", "RESEARCH_SHUTDOWN_TIMEOUT_MS",
	} {
		withUnsetEnv(t, key)
	}
}

func withUnsetEnv(t *testing.T, key string) {
	t.Helper()
	oldValue, hadValue := os.LookupEnv(key)
	if err := os.Unsetenv(key); err != nil {
		t.Fatalf("unset %s: %v", key, err)
	}
	t.Cleanup(func() {
		if hadValue {
			_ = os.Setenv(key, oldValue)
			return
		}
		_ = os.Unsetenv(key)
	})
}
