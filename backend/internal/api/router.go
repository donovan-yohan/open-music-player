package api

import (
	"context"
	"encoding/json"
	"net/http"
	"os"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/discovery"
	"github.com/openmusicplayer/backend/internal/health"
	"github.com/openmusicplayer/backend/internal/listenbrainz"
	"github.com/openmusicplayer/backend/internal/logger"
	"github.com/openmusicplayer/backend/internal/matcher"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/metrics"
	"github.com/openmusicplayer/backend/internal/middleware"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
	"github.com/openmusicplayer/backend/internal/observability"
	"github.com/openmusicplayer/backend/internal/preview"
	"github.com/openmusicplayer/backend/internal/queue"
	"github.com/openmusicplayer/backend/internal/search"
	"github.com/openmusicplayer/backend/internal/validators"
	"github.com/openmusicplayer/backend/internal/websocket"
)

type Router struct {
	jamHandlers             *JamHandlers
	connectHandlers         *ConnectHandlers
	mux                     *http.ServeMux
	authHandlers            *auth.Handlers
	authService             *auth.Service
	searchHandlers          *search.Handlers
	browseHandlers          *BrowseHandlers
	musicbrainzHandlers     *musicbrainz.Handlers
	wsHandler               *websocket.Handler
	validatorHandlers       *validators.Handlers
	matcherHandlers         *matcher.Handler
	libraryHandlers         *LibraryHandlers
	trackOverrideHandlers   *TrackMetadataOverrideHandlers
	analysisHandlers        *AnalysisHandlers
	playAlongHandlers       *PlayAlongHandlers
	stemsHandlers           *StemsHandlers
	playbackHandlers        *PlaybackHandlers
	radioHandlers           *RadioHandlers
	queueHandlers           *queue.Handlers
	discoveryHandlers       *discovery.Handlers
	discoveryPreview        *preview.Catalog
	catalog                 *CatalogHandlers
	recordingAdd            *RecordingAddHandlers
	podcastsEnabled         bool
	weeklyHandlers          *WeeklyHandlers
	releaseRadarHandlers    *ReleaseRadarHandlers
	agentToolsHandler       http.Handler
	playlistHandlers        *PlaylistHandlers
	playlistImportHandlers  *PlaylistImportHandlers
	playlistMixHandlers     *PlaylistMixHandlers
	autoBlendHandlers       *PlaylistAutoBlendHandlers
	smartReorderHandlers    *PlaylistSmartReorderHandlers
	nearbyTracksHandlers    *NearbyTracksHandlers
	listenBrainzHandlers    *ListenBrainzHandlers
	mixPlanHandlers         *MixPlanHandlers
	mixExchangeHandlers     *MixExchangeHandlers
	downloadHandlers        *DownloadHandlers
	sourceSelectionHandlers *SourceSelectionHandlers
	maintenanceHandlers     *MaintenanceHandlers
	playEventHandlers       *PlayEventHandlers
	djLineupHandlers        *DJLineupHandlers
	djPinHandlers           *DJPinHandlers
	researchHandlers        *ResearchHandlers
	healthHandler           *health.Handler
	metricsHandler          http.HandlerFunc
	corsAllowedOrigins      []string
	handler                 http.Handler
}

var defaultCORSAllowedOrigins = []string{
	"http://localhost:18145",
	"http://127.0.0.1:18145",
}

// RouterConfig holds configuration for creating a new router
type RouterConfig struct {
	Telemetry *observability.Runtime
	// ResponseTransforms enables production timing/gzip/ETag inside telemetry.
	ResponseTransforms      bool
	Logger                  *logger.Logger
	JamHandlers             *JamHandlers
	ConnectHandlers         *ConnectHandlers
	AuthHandlers            *auth.Handlers
	AuthService             *auth.Service
	SearchHandlers          *search.Handlers
	MBClient                *musicbrainz.Client
	MetadataIndex           *metadataindex.Index
	MBHandlers              *musicbrainz.Handlers
	ArtistPopularity        *listenbrainz.PopularityService
	LocalEnrichmentEnabled  bool
	WSHandler               *websocket.Handler
	MatcherHandlers         *matcher.Handler
	LibraryHandlers         *LibraryHandlers
	LibraryUploadHandlers   *LibraryUploadHandlers
	TrackOverrideHandlers   *TrackMetadataOverrideHandlers
	AnalysisHandlers        *AnalysisHandlers
	PlayAlongHandlers       *PlayAlongHandlers
	StemsHandlers           *StemsHandlers
	PlaybackHandlers        *PlaybackHandlers
	RadioHandlers           *RadioHandlers
	QueueHandlers           *queue.Handlers
	DiscoveryHandlers       *discovery.Handlers
	RecordingSources        recordingSourceFinder
	DiscoveryPreview        *preview.Catalog
	Catalog                 *CatalogHandlers
	RecordingAdd            *RecordingAddHandlers
	Podcasts                podcastCatalog
	WeeklyHandlers          *WeeklyHandlers
	ReleaseRadarHandlers    *ReleaseRadarHandlers
	AgentToolsHandler       http.Handler
	PlaylistHandlers        *PlaylistHandlers
	PlaylistImportHandlers  *PlaylistImportHandlers
	PlaylistMixHandlers     *PlaylistMixHandlers
	AutoBlendHandlers       *PlaylistAutoBlendHandlers
	SmartReorderHandlers    *PlaylistSmartReorderHandlers
	NearbyTracksHandlers    *NearbyTracksHandlers
	ListenBrainzHandlers    *ListenBrainzHandlers
	MixPlanHandlers         *MixPlanHandlers
	MixExchangeHandlers     *MixExchangeHandlers
	DownloadHandlers        *DownloadHandlers
	SourceSelectionHandlers *SourceSelectionHandlers
	MaintenanceHandlers     *MaintenanceHandlers
	PlayEventHandlers       *PlayEventHandlers
	DJLineupHandlers        *DJLineupHandlers
	DJPinHandlers           *DJPinHandlers
	ResearchHandlers        *ResearchHandlers
	HealthHandler           *health.Handler
	Metrics                 *metrics.Metrics
	CORSAllowedOrigins      []string
}

func NewRouter(authHandlers *auth.Handlers, authService *auth.Service, searchHandlers *search.Handlers, mbClient *musicbrainz.Client, mbHandlers *musicbrainz.Handlers, wsHandler *websocket.Handler, matcherHandlers *matcher.Handler, libraryHandlers *LibraryHandlers, queueHandlers *queue.Handlers, playlistHandlers *PlaylistHandlers, downloadHandlers *DownloadHandlers) *Router {
	return NewRouterWithConfig(&RouterConfig{
		AuthHandlers:     authHandlers,
		AuthService:      authService,
		SearchHandlers:   searchHandlers,
		MBClient:         mbClient,
		MBHandlers:       mbHandlers,
		WSHandler:        wsHandler,
		MatcherHandlers:  matcherHandlers,
		LibraryHandlers:  libraryHandlers,
		QueueHandlers:    queueHandlers,
		PlaylistHandlers: playlistHandlers,
		DownloadHandlers: downloadHandlers,
	})
}

func NewRouterWithConfig(cfg *RouterConfig) *Router {
	validatorRegistry := validators.DefaultRegistry()

	var metricsHandler http.HandlerFunc
	if cfg.Metrics != nil {
		metricsHandler = cfg.Metrics.Handler()
	}

	corsAllowedOrigins := cfg.CORSAllowedOrigins
	if corsAllowedOrigins == nil {
		corsAllowedOrigins = defaultCORSAllowedOrigins
	}

	r := &Router{
		jamHandlers:             cfg.JamHandlers,
		connectHandlers:         cfg.ConnectHandlers,
		mux:                     http.NewServeMux(),
		authHandlers:            cfg.AuthHandlers,
		authService:             cfg.AuthService,
		searchHandlers:          cfg.SearchHandlers,
		browseHandlers:          &BrowseHandlers{mbClient: cfg.MBClient, index: cfg.MetadataIndex, popularity: cfg.ArtistPopularity, sources: cfg.RecordingSources},
		musicbrainzHandlers:     cfg.MBHandlers,
		wsHandler:               cfg.WSHandler,
		validatorHandlers:       validators.NewHandlers(validatorRegistry),
		matcherHandlers:         cfg.MatcherHandlers,
		libraryHandlers:         cfg.LibraryHandlers,
		trackOverrideHandlers:   cfg.TrackOverrideHandlers,
		analysisHandlers:        cfg.AnalysisHandlers,
		playAlongHandlers:       cfg.PlayAlongHandlers,
		stemsHandlers:           cfg.StemsHandlers,
		playbackHandlers:        cfg.PlaybackHandlers,
		radioHandlers:           cfg.RadioHandlers,
		queueHandlers:           cfg.QueueHandlers,
		discoveryHandlers:       cfg.DiscoveryHandlers,
		discoveryPreview:        cfg.DiscoveryPreview,
		catalog:                 cfg.Catalog,
		recordingAdd:            cfg.RecordingAdd,
		podcastsEnabled:         cfg.Podcasts != nil && cfg.Podcasts.Enabled(),
		weeklyHandlers:          cfg.WeeklyHandlers,
		releaseRadarHandlers:    cfg.ReleaseRadarHandlers,
		agentToolsHandler:       cfg.AgentToolsHandler,
		playlistHandlers:        cfg.PlaylistHandlers,
		playlistImportHandlers:  cfg.PlaylistImportHandlers,
		playlistMixHandlers:     cfg.PlaylistMixHandlers,
		autoBlendHandlers:       cfg.AutoBlendHandlers,
		smartReorderHandlers:    cfg.SmartReorderHandlers,
		nearbyTracksHandlers:    cfg.NearbyTracksHandlers,
		listenBrainzHandlers:    cfg.ListenBrainzHandlers,
		mixPlanHandlers:         cfg.MixPlanHandlers,
		mixExchangeHandlers:     cfg.MixExchangeHandlers,
		downloadHandlers:        cfg.DownloadHandlers,
		sourceSelectionHandlers: cfg.SourceSelectionHandlers,
		maintenanceHandlers:     cfg.MaintenanceHandlers,
		playEventHandlers:       cfg.PlayEventHandlers,
		djLineupHandlers:        cfg.DJLineupHandlers,
		djPinHandlers:           cfg.DJPinHandlers,
		researchHandlers:        cfg.ResearchHandlers,
		healthHandler:           cfg.HealthHandler,
		metricsHandler:          metricsHandler,
		corsAllowedOrigins:      corsAllowedOrigins,
	}
	r.setupRoutes()
	r.registerPodcasts(cfg.Podcasts)
	cfg.LibraryUploadHandlers.register(r)
	if cfg.LocalEnrichmentEnabled && cfg.AuthService != nil {
		h := &localEnrichmentHandler{client: cfg.MBClient, active: make(map[uuid.UUID]struct{})}
		r.mux.HandleFunc("POST "+localEnrichmentPath, h.endpoint(r.withAuth))
	}
	telemetry := cfg.Telemetry
	if telemetry == nil {
		telemetry, _ = observability.New(context.Background(), observability.DefaultConfig())
	}
	log := cfg.Logger
	if log == nil {
		log = telemetry.Logger(&logger.Config{Level: logger.ParseLevel(os.Getenv("LOG_LEVEL"))})
	}
	routes := middleware.CORS(r.corsAllowedOrigins)(logger.RecoveryMiddlewareWithLogger(log, r.mux))
	// Transformations remain inside the single observer so status/bytes describe
	// the response actually sent (including conditional 304 and compression).
	var response http.Handler = routes
	if cfg.ResponseTransforms {
		transformed := middleware.Gzip(middleware.ETag(routes))
		response = middleware.Timing(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			// Media responses require identity encoding and an exact content length.
			if req.Pattern == discoveryPreviewPattern || req.Pattern == catalogStreamPattern || req.Pattern == podcastAudioPattern || req.Pattern == podcastArtPattern {
				routes.ServeHTTP(w, req)
				return
			}
			transformed.ServeHTTP(w, req)
		}))
	}
	r.handler = telemetry.HTTPWithLogger(response, log, func(event logger.HTTPCompletion) {
		if cfg.Metrics != nil {
			cfg.Metrics.RecordRequest(event.Method, event.Route, event.Status, event.Duration)
		}
	})
	return r
}

func (r *Router) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	// Resolve only trusted registration text, not raw request paths. ServeMux
	// still owns dispatch, path values, redirect behavior and method handling.
	_, pattern := r.mux.Handler(req)
	req.Pattern = pattern
	r.handler.ServeHTTP(w, req)
}

func (r *Router) setupRoutes() {
	hostJamMux := http.NewServeMux()
	r.jamHandlers.RegisterHostRoutes(hostJamMux)
	for _, pattern := range []string{
		"POST /api/v1/jams", "GET /api/v1/jams/{jamId}",
		"POST /api/v1/jams/{jamId}/invites", "PUT /api/v1/jams/{jamId}/host",
		"PUT /api/v1/jams/{jamId}/requests/{requestId}", "DELETE /api/v1/jams/{jamId}",
		"POST /api/v1/jams/{jamId}/requests/{requestId}/approval", "DELETE /api/v1/jams/{jamId}/members/{memberId}",
	} {
		r.mux.HandleFunc(pattern, r.withJamHostAuth(hostJamMux.ServeHTTP))
	}
	r.jamHandlers.RegisterGuestRoutes(r.mux)
	r.jamHandlers.RegisterGuestWebRoutes(r.mux)

	// Private device visibility, including authenticated fail-closed Redis-off routes.
	for _, path := range []string{"GET /api/v1/me/devices", "POST /api/v1/me/devices", "PUT /api/v1/me/devices/{id}", "DELETE /api/v1/me/devices/{id}"} {
		r.mux.HandleFunc(path, r.withConnect(r.connectHandlers.ServeHTTP))
	}
	// Private async-agent gateway. It is absent, rather than merely unauthenticated,
	// until the server is configured with a service token.
	if r.agentToolsHandler != nil {
		r.mux.Handle("/internal/agent-tools/v1/", r.agentToolsHandler)
	}

	// Health check endpoints (Kubernetes-compatible)
	if r.healthHandler != nil {
		r.mux.HandleFunc("GET /health", r.healthHandler.HealthHandler)
		r.mux.HandleFunc("GET /health/live", r.healthHandler.LivenessHandler)
		r.mux.HandleFunc("GET /health/ready", r.healthHandler.ReadinessHandler)
		r.mux.HandleFunc("GET /sysinfo", r.healthHandler.SysInfoHandler)
	} else {
		// Fallback to simple health check if handler not configured
		r.mux.HandleFunc("GET /health", defaultHealthHandler)
	}

	// Metrics endpoint (Prometheus-compatible)
	if r.metricsHandler != nil {
		r.mux.HandleFunc("GET /metrics", r.metricsHandler)
	}

	// Auth routes (no auth required)
	r.mux.HandleFunc("POST /api/v1/auth/register", r.authHandlers.Register)
	r.mux.HandleFunc("POST /api/v1/auth/login", r.authHandlers.Login)
	r.mux.HandleFunc("POST /api/v1/auth/refresh", r.authHandlers.Refresh)

	// Auth routes (auth required)
	r.mux.HandleFunc("POST /api/v1/auth/logout", r.withAuth(r.authHandlers.Logout))

	// Search routes - local database (auth required)
	r.mux.HandleFunc("GET /api/v1/search", r.withAuth(r.searchHandlers.Search))
	r.mux.HandleFunc("GET /api/v1/search/recordings", r.withAuth(r.searchHandlers.SearchRecordings))
	r.mux.HandleFunc("GET /api/v1/search/artists", r.withAuth(r.searchHandlers.SearchArtists))
	r.mux.HandleFunc("GET /api/v1/search/releases", r.withAuth(r.searchHandlers.SearchReleases))

	// Search routes - MusicBrainz with caching (auth required)
	r.mux.HandleFunc("GET /api/v1/musicbrainz/search/tracks", r.withAuth(r.musicbrainzHandlers.SearchTracks))
	r.mux.HandleFunc("GET /api/v1/musicbrainz/search/artists", r.withAuth(r.musicbrainzHandlers.SearchArtists))
	r.mux.HandleFunc("GET /api/v1/musicbrainz/search/albums", r.withAuth(r.musicbrainzHandlers.SearchAlbums))

	// Browse/discovery routes (auth required)
	r.registerCatalog()
	r.recordingAdd.register(r.mux, r.withAuth)
	r.registerDiscoveryPreview()
	r.registerDiscoveryAuditionSource()
	if h := r.weeklyHandlers; h != nil {
		r.mux.HandleFunc("GET /api/v1/me/discovery/weekly", r.withWeeklyAuth(h.Weekly))
		r.mux.HandleFunc("GET /api/v1/me/discovery/preferences", r.withWeeklyAuth(h.Preferences))
		r.mux.HandleFunc("PUT /api/v1/me/discovery/preferences", r.withWeeklyAuth(h.PutPreferences))
		r.mux.HandleFunc("GET /api/v1/me/discovery/feedback/{recordingMbid}", r.withWeeklyAuth(h.GetFeedback))
		r.mux.HandleFunc("PUT /api/v1/me/discovery/feedback/{recordingMbid}", r.withWeeklyAuth(h.PutFeedback))
		r.mux.HandleFunc("POST /api/v1/me/discovery/preferences/reset", r.withWeeklyAuth(h.Reset))
		r.mux.HandleFunc("GET /api/v1/me/discovery/preferences/export", r.withWeeklyAuth(h.Export))
	}
	if r.releaseRadarHandlers != nil {
		r.mux.HandleFunc("GET /api/v1/me/discovery/releases", r.withAuth(r.releaseRadarHandlers.Releases))
		r.mux.HandleFunc("GET /api/v1/me/discovery/releases/{recording}/membership", r.withAuth(r.releaseRadarHandlers.Membership))
	} else {
		r.mux.HandleFunc("GET /api/v1/me/discovery/releases", r.withAuth(unavailableHandler("Release discovery is unavailable")))
		r.mux.HandleFunc("GET /api/v1/me/discovery/releases/{recording}/membership", r.withAuth(unavailableHandler("Release discovery is unavailable")))
	}
	if r.discoveryHandlers != nil {
		r.mux.HandleFunc("GET /api/v1/discovery/search", r.withAuth(r.discoveryHandlers.Search))
		r.mux.HandleFunc("GET /api/v1/discovery/catalog", r.withAuth(r.discoveryHandlers.CatalogSearch))
		r.mux.HandleFunc("POST /api/v1/discovery/resolve-url", r.withAuth(r.discoveryHandlers.ResolveURL))
		r.mux.HandleFunc("POST /api/v1/discovery/assist", r.withAuth(r.discoveryHandlers.Assist))
	} else {
		r.mux.HandleFunc("GET /api/v1/discovery/search", r.withAuth(unavailableHandler("Discovery search is unavailable")))
		r.mux.HandleFunc("GET /api/v1/discovery/catalog", r.withAuth(unavailableHandler("Catalog search is unavailable")))
		r.mux.HandleFunc("POST /api/v1/discovery/resolve-url", r.withAuth(unavailableHandler("Discovery URL resolver is unavailable")))
		r.mux.HandleFunc("POST /api/v1/discovery/assist", r.withAuth(unavailableHandler("Discovery assist is unavailable")))
	}
	if r.sourceSelectionHandlers != nil {
		r.mux.HandleFunc("POST /api/v1/source-selections", r.withAuth(r.sourceSelectionHandlers.Create))
		r.mux.HandleFunc("GET /api/v1/source-selections", r.withAuth(r.sourceSelectionHandlers.List))
		r.mux.HandleFunc("GET /api/v1/source-selections/{id}", r.withAuth(r.sourceSelectionHandlers.Get))
	} else {
		sourceSelectionUnavailable := r.withAuth(unavailableHandler("Source selections are unavailable"))
		r.mux.HandleFunc("POST /api/v1/source-selections", sourceSelectionUnavailable)
		r.mux.HandleFunc("GET /api/v1/source-selections", sourceSelectionUnavailable)
		r.mux.HandleFunc("GET /api/v1/source-selections/{id}", sourceSelectionUnavailable)
	}
	// Durable research is independently authenticated and persisted; it never
	// shares the Redis queue/download worker path. Register disabled handlers so
	// auth is evaluated before an availability response.
	if r.researchHandlers != nil {
		r.mux.HandleFunc("POST /api/v1/research-jobs", r.withAuth(r.researchHandlers.Create))
		r.mux.HandleFunc("GET /api/v1/research-jobs/{id}", r.withAuth(r.researchHandlers.Get))
		r.mux.HandleFunc("GET /api/v1/research-jobs/{id}/events", r.withAuth(r.researchHandlers.Events))
		r.mux.HandleFunc("POST /api/v1/research-jobs/{id}/cancel", r.withAuth(r.researchHandlers.Cancel))
		r.mux.HandleFunc("POST /api/v1/research-jobs/{id}/retry", r.withAuth(r.researchHandlers.Retry))
		r.mux.HandleFunc("POST /api/v1/research-jobs/{id}/reviews", r.withAuth(r.researchHandlers.Review))
	} else {
		researchUnavailable := r.withAuth(unavailableHandler("Research jobs are unavailable"))
		r.mux.HandleFunc("POST /api/v1/research-jobs", researchUnavailable)
		r.mux.HandleFunc("GET /api/v1/research-jobs/{id}", researchUnavailable)
		r.mux.HandleFunc("GET /api/v1/research-jobs/{id}/events", researchUnavailable)
		r.mux.HandleFunc("POST /api/v1/research-jobs/{id}/cancel", researchUnavailable)
		r.mux.HandleFunc("POST /api/v1/research-jobs/{id}/retry", researchUnavailable)
		r.mux.HandleFunc("POST /api/v1/research-jobs/{id}/reviews", researchUnavailable)
	}
	r.mux.HandleFunc("GET /api/v1/artists/{mb_id}", r.withAuth(r.browseHandlers.GetArtist))
	r.mux.HandleFunc("GET /api/v1/artists/{mb_id}/discography", r.withAuth(r.browseHandlers.GetArtistDiscography))
	r.mux.HandleFunc("GET /api/v1/artists/{mb_id}/top-tracks", r.withAuth(r.browseHandlers.GetArtistTopTracks))
	r.mux.HandleFunc("GET /api/v1/artists/{mb_id}/search", r.withAuth(r.browseHandlers.GetArtistCatalogSearch))
	r.mux.HandleFunc("GET /api/v1/release-groups/{mb_id}/editions", r.withAuth(r.browseHandlers.GetReleaseGroupEditions))
	r.mux.HandleFunc("GET /api/v1/albums/{mb_id}", r.withAuth(r.browseHandlers.GetAlbum))
	r.mux.HandleFunc("GET /api/v1/albums/{mb_id}/tracklist", r.withAuth(r.browseHandlers.GetAlbumTracklist))
	r.mux.HandleFunc("GET /api/v1/tracks/{mb_id}", r.withAuth(r.browseHandlers.GetTrack))

	// WebSocket route (auth via query param)
	r.mux.HandleFunc("GET /api/v1/ws/progress", r.wsHandler.ServeWS)

	// URL validation routes (auth required)
	r.mux.HandleFunc("POST /api/v1/validate/url", r.withAuth(r.validatorHandlers.ValidateURL))
	r.mux.HandleFunc("GET /api/v1/validate/url", r.withAuth(r.validatorHandlers.ValidateURLQuery))
	r.mux.HandleFunc("GET /api/v1/validate/sources", r.withAuth(r.validatorHandlers.GetSupportedSources))

	// Auto-matching routes (auth required)
	r.mux.HandleFunc("POST /api/v1/match", r.withAuth(r.matcherHandlers.HandleMatch))
	r.mux.HandleFunc("POST /api/v1/tracks/{id}/match", r.withAuth(r.matcherHandlers.HandleMatchTrack))
	r.mux.HandleFunc("POST /api/v1/tracks/{id}/confirm-match", r.withAuth(r.matcherHandlers.HandleConfirmMatch))
	r.mux.HandleFunc("POST /api/v1/tracks/{id}/link-mb", r.withAuth(r.matcherHandlers.HandleLinkMB))

	// Exact stored recording identity/current-account membership; not playback grants.
	r.mux.HandleFunc("GET /api/v1/catalog/recordings/{mb_id}/resolution", r.withAuth(r.libraryHandlers.ResolveCatalogRecording))
	source := r.withAuth(r.browseHandlers.GetRecordingSource)
	r.mux.HandleFunc("GET /api/v1/catalog/recordings/{mb_id}/source", func(w http.ResponseWriter, req *http.Request) {
		w.Header().Set("Cache-Control", "private, no-store")
		source(w, req)
	})
	// Conditional stored-membership surface; legacy numeric Add stays unchanged.
	r.mux.HandleFunc("POST /api/v1/catalog/recordings/{mb_id}/membership", r.withAuth(r.libraryHandlers.AddCatalogMembership))

	// Library routes (auth required)
	r.mux.HandleFunc("GET /api/v1/library", r.withAuth(r.libraryHandlers.GetLibrary))
	r.mux.HandleFunc("POST /api/v1/library/tracks/{track_id}", r.withAuth(r.libraryHandlers.AddTrackToLibrary))
	r.mux.HandleFunc("DELETE /api/v1/library/tracks/{track_id}", r.withAuth(r.libraryHandlers.RemoveTrackFromLibrary))
	r.mux.HandleFunc("POST /api/v1/library/tracks/{track_id}/like", r.withAuth(r.libraryHandlers.LikeTrack))
	r.mux.HandleFunc("DELETE /api/v1/library/tracks/{track_id}/like", r.withAuth(r.libraryHandlers.UnlikeTrack))
	// Per-user manual metadata correction (issue #344). Overrides are display-layer
	// only and never reach the MusicBrainz matcher or the track identity hash.
	if r.trackOverrideHandlers != nil {
		r.mux.HandleFunc("PUT /api/v1/tracks/{track_id}/metadata-override", r.withAuth(r.trackOverrideHandlers.UpdateTrackMetadataOverride))
	} else {
		r.mux.HandleFunc("PUT /api/v1/tracks/{track_id}/metadata-override", r.withAuth(unavailableHandler("Metadata editing is unavailable")))
	}
	if r.analysisHandlers != nil {
		r.mux.HandleFunc("GET /api/v1/tracks/{track_id}/analysis", r.withAuth(r.analysisHandlers.GetTrackAnalysis))
		r.mux.HandleFunc("PATCH /api/v1/tracks/{track_id}/analysis/overrides", r.withAuth(r.analysisHandlers.UpdateTrackAnalysisOverrides))
	} else {
		r.mux.HandleFunc("GET /api/v1/tracks/{track_id}/analysis", r.withAuth(unavailableHandler("Track analysis is unavailable")))
		r.mux.HandleFunc("PATCH /api/v1/tracks/{track_id}/analysis/overrides", r.withAuth(unavailableHandler("Track analysis is unavailable")))
	}
	if r.playAlongHandlers != nil {
		r.mux.HandleFunc("GET /api/v1/tracks/{track_id}/play-along", r.withAuth(r.playAlongHandlers.get))
		r.mux.HandleFunc("POST /api/v1/tracks/{track_id}/play-along/chords", r.withAuth(r.playAlongHandlers.requestChords))
	} else {
		disabled := func(w http.ResponseWriter, _ *http.Request) {
			w.Header().Set("Cache-Control", "private, no-store")
			writeLibraryError(w, http.StatusNotFound, "PLAY_ALONG_DISABLED", "play along is not enabled")
		}
		r.mux.HandleFunc("GET /api/v1/tracks/{track_id}/play-along", r.withAuth(disabled))
		r.mux.HandleFunc("POST /api/v1/tracks/{track_id}/play-along/chords", r.withAuth(disabled))
	}
	// Harmonic candidate search is only wired with its optional mix handler. A
	// configured but disabled handler answers 404 after the ordinary auth boundary.
	if r.nearbyTracksHandlers != nil {
		r.mux.HandleFunc("GET /api/v1/tracks/nearby", r.withAuth(r.nearbyTracksHandlers.GetNearbyTracks))
	}
	// ListenBrainz similar-artist candidate expansion (issue #392). The path
	// segment is an artist MBID, so this hangs off /artists/{artist_mbid} like
	// the other MBID-keyed browse routes rather than off tracks/{track_id},
	// whose segment is a numeric DB track ID everywhere else in this API.
	// Registered only when wired so legacy construction keeps the route absent
	// rather than unauthenticated; the handler itself 404s when the flag is
	// disabled.
	if r.listenBrainzHandlers != nil {
		r.mux.HandleFunc("GET /api/v1/artists/{artist_mbid}/similar-artists", r.withAuth(r.listenBrainzHandlers.GetSimilarArtists))
	}
	// Opt-in, on-demand stem separation. Registered even when disabled so auth is
	// evaluated before an availability response, and never as a library sweep.
	if r.stemsHandlers != nil {
		r.mux.HandleFunc("POST /api/v1/tracks/{track_id}/stems", r.withAuth(r.stemsHandlers.RequestStems))
		r.mux.HandleFunc("GET /api/v1/tracks/{track_id}/stems", r.withAuth(r.stemsHandlers.GetStems))
		r.mux.HandleFunc("GET /api/v1/tracks/{track_id}/stems/observed-members", r.withAuth(r.stemsHandlers.GetObservedStemMembers))
	} else {
		stemsUnavailable := r.withAuth(unavailableHandler("Stem separation is unavailable"))
		r.mux.HandleFunc("POST /api/v1/tracks/{track_id}/stems", stemsUnavailable)
		r.mux.HandleFunc("GET /api/v1/tracks/{track_id}/stems", stemsUnavailable)
		r.mux.HandleFunc("GET /api/v1/tracks/{track_id}/stems/observed-members", stemsUnavailable)
	}

	// Direct playback/download URL issuance (auth required)
	if r.playbackHandlers != nil {
		r.mux.HandleFunc("POST /api/v1/playback/urls", r.withAuth(r.playbackHandlers.CreatePlaybackURLs))
	} else {
		r.mux.HandleFunc("POST /api/v1/playback/urls", r.withAuth(unavailableHandler("Playback URL issuance is unavailable")))
	}

	if r.radioHandlers != nil {
		r.mux.HandleFunc("POST "+radioRecommendationsPath, r.radioHandlers.endpoint(r.withAuth))
	}

	// Queue routes (auth required, Redis-backed)
	if r.queueHandlers != nil {
		r.mux.HandleFunc("GET /api/v1/queue", r.withAuth(r.queueHandlers.GetQueue))
		r.mux.HandleFunc("POST /api/v1/queue/items", r.withAuth(r.queueHandlers.AddQueueItem))
		r.mux.HandleFunc("POST /api/v1/queue/items/{queueItemId}/retry", r.withAuth(r.queueHandlers.RetryQueueItem))
		r.mux.HandleFunc("DELETE /api/v1/queue/items/{queueItemId}", r.withAuth(r.queueHandlers.RemoveQueueItem))
		r.mux.HandleFunc("PUT /api/v1/queue/reorder", r.withAuth(r.queueHandlers.ReorderQueue))
		r.mux.HandleFunc("DELETE /api/v1/queue", r.withAuth(r.queueHandlers.ClearQueue))
	} else {
		queueUnavailable := r.withAuth(unavailableHandler("Redis queue support is disabled for this local mode"))
		r.mux.HandleFunc("GET /api/v1/queue", queueUnavailable)
		r.mux.HandleFunc("POST /api/v1/queue/items", queueUnavailable)
		r.mux.HandleFunc("POST /api/v1/queue/items/{queueItemId}/retry", queueUnavailable)
		r.mux.HandleFunc("DELETE /api/v1/queue/items/{queueItemId}", queueUnavailable)
		r.mux.HandleFunc("PUT /api/v1/queue/reorder", queueUnavailable)
		r.mux.HandleFunc("DELETE /api/v1/queue", queueUnavailable)
	}

	// Playlist routes (auth required)
	r.mux.HandleFunc("GET /api/v1/playlists", r.withAuth(r.playlistHandlers.ListPlaylists))
	r.mux.HandleFunc("POST /api/v1/playlists", r.withAuth(r.playlistHandlers.CreatePlaylist))
	r.mux.HandleFunc("GET /api/v1/playlists/{id}", r.withAuth(r.playlistHandlers.GetPlaylist))
	r.mux.HandleFunc("PUT /api/v1/playlists/{id}", r.withAuth(r.playlistHandlers.UpdatePlaylist))
	r.mux.HandleFunc("DELETE /api/v1/playlists/{id}", r.withAuth(r.playlistHandlers.DeletePlaylist))
	r.mux.HandleFunc("POST /api/v1/playlists/{id}/tracks", r.withAuth(r.playlistHandlers.AddTracks))
	r.mux.HandleFunc("POST /api/v1/playlists/{id}/private-tracks", r.withAuth(r.playlistHandlers.AddTracksToPrivatePlaylist))
	r.mux.HandleFunc("DELETE /api/v1/playlists/{id}/tracks/{trackId}", r.withAuth(r.playlistHandlers.RemoveTrack))
	r.mux.HandleFunc("POST /api/v1/playlists/{id}/tracks/batch-remove", r.withAuth(r.playlistHandlers.BatchRemoveTracks))
	r.mux.HandleFunc("PUT /api/v1/playlists/{id}/tracks/reorder", r.withAuth(r.playlistHandlers.ReorderTracks))
	// Flag-gated save-playlist-as-mix seam. The handler itself returns 404 when
	// the feature is disabled (ENABLE_PLAYLIST_MIX); when the handler is not wired
	// at all (legacy router construction) the route stays unregistered.
	if r.playlistMixHandlers != nil {
		r.mux.HandleFunc("POST /api/v1/playlists/{id}/mix", r.withAuth(r.playlistMixHandlers.CreateMixFromPlaylist))
	}
	// Auto-blend: derive a full mix plan with per-transition parameters from
	// analyzer facts. Registered only when wired so legacy construction keeps
	// the route absent rather than unauthenticated.
	if r.autoBlendHandlers != nil {
		r.mux.HandleFunc("POST /api/v1/playlists/{id}/auto-mix", r.withAuth(r.autoBlendHandlers.CreateAutoMixFromPlaylist))
	}
	// Smart reorder: sequence the playlist by DJ adjacency and keep the active
	// plan coherent with the persisted order in the same request.
	if r.smartReorderHandlers != nil {
		r.mux.HandleFunc("POST /api/v1/playlists/{id}/smart-reorder", r.withAuth(r.smartReorderHandlers.SmartReorderPlaylist))
	}
	if r.playlistImportHandlers != nil {
		r.mux.HandleFunc("GET /api/v1/playlists/{id}/source-sync", r.withAuth(r.playlistImportHandlers.InspectSourceSync))
		r.mux.HandleFunc("POST /api/v1/playlists/{id}/source-sync", r.withAuth(r.playlistImportHandlers.StartSourceSync))
		r.mux.HandleFunc("POST /api/v1/playlist-imports", r.withAuth(r.playlistImportHandlers.CreateImport))
		r.mux.HandleFunc("GET /api/v1/playlist-imports/{importJobId}", r.withAuth(r.playlistImportHandlers.GetImport))
	} else {
		playlistImportUnavailable := r.withAuth(unavailableHandler("Playlist import processing is disabled for this local mode"))
		r.mux.HandleFunc("GET /api/v1/playlists/{id}/source-sync", playlistImportUnavailable)
		r.mux.HandleFunc("POST /api/v1/playlists/{id}/source-sync", playlistImportUnavailable)
		r.mux.HandleFunc("POST /api/v1/playlist-imports", playlistImportUnavailable)
		r.mux.HandleFunc("GET /api/v1/playlist-imports/{importJobId}", playlistImportUnavailable)
	}

	// Saved mix plan routes (auth required). The server stores durable plan state only;
	// playback/rendering state stays client-side.
	r.mux.HandleFunc("GET /api/v1/mix-plans", r.withAuth(r.mixPlanHandlers.ListMixPlans))
	r.mux.HandleFunc("POST /api/v1/mix-plans", r.withAuth(r.mixPlanHandlers.CreateMixPlan))
	r.mux.HandleFunc("GET /api/v1/mix-plans/{mixPlanId}", r.withAuth(r.mixPlanHandlers.GetMixPlan))
	r.mux.HandleFunc("PUT /api/v1/mix-plans/{mixPlanId}", r.withAuth(r.mixPlanHandlers.UpdateMixPlan))
	if r.mixExchangeHandlers != nil {
		r.mux.HandleFunc("GET /api/v1/mix-plans/{mixPlanId}/export", r.withAuth(r.mixExchangeHandlers.ExportMixPlan))
		r.mux.HandleFunc("POST /api/v1/mix-plans/import", r.withAuth(r.mixExchangeHandlers.ImportMixPlan))
	}

	// Download routes (auth required, Redis/worker-backed)
	if r.downloadHandlers != nil {
		r.mux.HandleFunc("POST /api/v1/downloads", r.withAuth(r.downloadHandlers.CreateDownload))
		r.mux.HandleFunc("GET /api/v1/downloads", r.withAuth(r.downloadHandlers.GetUserJobs))
		r.mux.HandleFunc("GET /api/v1/downloads/{job_id}", r.withAuth(r.downloadHandlers.GetJob))
	} else {
		downloadUnavailable := r.withAuth(unavailableHandler("Download processing is disabled for this local mode"))
		r.mux.HandleFunc("POST /api/v1/downloads", downloadUnavailable)
		r.mux.HandleFunc("GET /api/v1/downloads", downloadUnavailable)
		r.mux.HandleFunc("GET /api/v1/downloads/{job_id}", downloadUnavailable)
	}

	// Play event routes (auth required): record a play and read personal history.
	if r.playEventHandlers != nil {
		r.mux.HandleFunc("POST /api/v1/me/plays", r.withAuth(r.playEventHandlers.RecordPlay))
		r.mux.HandleFunc("GET /api/v1/me/plays/history", r.withAuth(r.playEventHandlers.PlayHistory))
		r.mux.HandleFunc("GET /api/v1/me/plays/recent", r.withAuth(r.playEventHandlers.RecentlyPlayed))
		r.mux.HandleFunc("GET /api/v1/me/plays/top", r.withAuth(r.playEventHandlers.TopTracks))
	} else {
		playEventUnavailable := r.withAuth(unavailableHandler("Play history is unavailable"))
		r.mux.HandleFunc("POST /api/v1/me/plays", playEventUnavailable)
		r.mux.HandleFunc("GET /api/v1/me/plays/history", playEventUnavailable)
		r.mux.HandleFunc("GET /api/v1/me/plays/recent", playEventUnavailable)
		r.mux.HandleFunc("GET /api/v1/me/plays/top", playEventUnavailable)
		r.mux.HandleFunc("POST /api/v1/plays/skip", playEventUnavailable)
	}

	// Skip reporting: optional client telemetry feeding skip-aware DJ sequencing.
	if r.playEventHandlers != nil {
		r.mux.HandleFunc("POST /api/v1/plays/skip", r.withAuth(r.playEventHandlers.RecordSkip))
	}

	// Deterministic, data-only lineup generation for a personalized DJ session.
	if r.djLineupHandlers != nil {
		r.mux.HandleFunc("GET /api/v1/dj/lineup", r.withAuth(r.djLineupHandlers.GetLineup))
	}

	// DJ vibe pin lifecycle: capture, read, and clear the user's pinned vibe envelope.
	if r.djPinHandlers != nil {
		r.mux.HandleFunc("POST /api/v1/dj/pin", r.withAuth(r.djPinHandlers.CreatePin))
		r.mux.HandleFunc("GET /api/v1/dj/pin", r.withAuth(r.djPinHandlers.GetPin))
		r.mux.HandleFunc("DELETE /api/v1/dj/pin", r.withAuth(r.djPinHandlers.DeletePin))
	}

	// Maintenance repair routes (auth required)
	if r.maintenanceHandlers != nil {
		r.mux.HandleFunc("POST /api/v1/maintenance/repair", r.withAuth(r.maintenanceHandlers.RepairTracks))
	} else {
		r.mux.HandleFunc("POST /api/v1/maintenance/repair", r.withAuth(unavailableHandler("Maintenance repair is unavailable")))
	}
}

func unavailableHandler(message string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusServiceUnavailable)
		json.NewEncoder(w).Encode(map[string]string{
			"code":    "SERVICE_DISABLED",
			"message": message,
		})
	}
}

// Jam SQL owns the current-generation check under its users -> jams locks.
// Never hold withConnect's outer user FOR SHARE transaction here: the Jam
// repository takes FOR UPDATE on that same user via another connection.
func (r *Router) withJamHostAuth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, req *http.Request) {
		response := &connectResponse{header: make(http.Header)}
		ctx, cancel := context.WithTimeout(req.Context(), 5*time.Second)
		defer cancel()
		r.withAuth(next)(response, req.WithContext(ctx))
		for name, values := range response.header {
			w.Header()[name] = values
		}
		jamHeaders(w)
		if response.status == 0 {
			response.status = http.StatusOK
		}
		w.WriteHeader(response.status)
		if response.status != http.StatusNoContent {
			_, _ = w.Write(response.body.Bytes())
		}
	}
}

func (r *Router) withAuth(next http.HandlerFunc) http.HandlerFunc {
	middleware := auth.Middleware(r.authService)
	return func(w http.ResponseWriter, req *http.Request) {
		middleware(next).ServeHTTP(w, req)
	}
}

func defaultHealthHandler(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	json.NewEncoder(w).Encode(map[string]string{
		"status": "ok",
	})
}
