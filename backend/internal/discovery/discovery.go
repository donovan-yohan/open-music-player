package discovery

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os/exec"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
	"github.com/openmusicplayer/backend/internal/preview"
)

const (
	ProviderStatusOK          = "ok"
	ProviderStatusTimeout     = "timeout"
	ProviderStatusFailed      = "failed"
	ProviderStatusDisabled    = "disabled"
	ProviderStatusUnsupported = "unsupported"

	ErrProviderTimeout     = "PROVIDER_TIMEOUT"
	ErrProviderDisabled    = "PROVIDER_DISABLED"
	ErrProviderUnsupported = "PROVIDER_UNSUPPORTED"
	ErrProviderUnavailable = "PROVIDER_UNAVAILABLE"
	ErrProviderBadResponse = "PROVIDER_BAD_RESPONSE"

	// CatalogProvider is the pseudo-provider name callers include to opt into
	// MusicBrainz catalog grouping. Provider-scoped, source-only searches omit
	// it so fast source results are never held behind a slow or failing catalog
	// lookup.
	CatalogProvider = "musicbrainz"
)

// Candidate is the normalized source result returned to mobile clients. It is
// deliberately not playable until the download worker stores it locally.
type Candidate struct {
	CandidateID  string                 `json:"candidateId"`
	Provider     string                 `json:"provider"`
	SourceID     string                 `json:"sourceId,omitempty"`
	SourceURL    string                 `json:"sourceUrl"`
	Title        string                 `json:"title"`
	Artist       string                 `json:"artist,omitempty"`
	Uploader     string                 `json:"uploader,omitempty"`
	DurationMs   int                    `json:"durationMs,omitempty"`
	ThumbnailURL string                 `json:"thumbnailUrl,omitempty"`
	Downloadable bool                   `json:"downloadable"`
	Playable     bool                   `json:"playable"`
	Explicit     *bool                  `json:"explicit"`
	Metadata     map[string]interface{} `json:"metadata,omitempty"`
}

type ProviderError struct {
	Code           string   `json:"code"`
	Message        string   `json:"message"`
	FailedSections []string `json:"failedSections,omitempty"`
}

type ProviderSummary struct {
	Provider    string         `json:"provider"`
	Status      string         `json:"status"`
	ResultCount int            `json:"resultCount"`
	ElapsedMs   int64          `json:"elapsedMs"`
	Error       *ProviderError `json:"error,omitempty"`

	refused bool // The provider turned this server away for part of the search.
}

type SearchResponse struct {
	Query              string            `json:"query"`
	Results            []Candidate       `json:"results"`
	Sections           []SearchSection   `json:"sections"`
	Providers          []ProviderSummary `json:"providers"`
	SelectionRequired  bool              `json:"selectionRequired"`
	SelectionSessionID string            `json:"selectionSessionId,omitempty"`
	// Kept as an empty-compatible legacy field while callers transition to the
	// neutral source-session contract. Discovery does not set a recommendation.
	RecommendedCandidateID string     `json:"recommendedCandidateId,omitempty"`
	SelectionExpiresAt     *time.Time `json:"selectionExpiresAt,omitempty"`
}

// Keep Preview's exact-key hint out of the shared candidate, Assist and
// selection snapshots. Only the ordinary Search HTTP results carry it.
type searchHTTPResponse struct {
	SearchResponse
	Results []searchResult `json:"results"`
}

type searchResult struct {
	Candidate
	PreviewSourceURL string `json:"previewSourceUrl,omitempty"`
}

type SearchSection struct {
	Kind  string       `json:"kind"`
	Title string       `json:"title"`
	Items []SearchItem `json:"items"`
}

type SearchItem struct {
	Kind        string     `json:"kind"`
	ID          string     `json:"id,omitempty"`
	Title       string     `json:"title"`
	Subtitle    string     `json:"subtitle,omitempty"`
	Artist      string     `json:"artist,omitempty"`
	ArtistMBID  string     `json:"artistMbid,omitempty"`
	Album       string     `json:"album,omitempty"`
	AlbumMBID   string     `json:"albumMbid,omitempty"`
	DurationMs  int        `json:"durationMs,omitempty"`
	ReleaseDate string     `json:"releaseDate,omitempty"`
	Score       int        `json:"score,omitempty"`
	Candidate   *Candidate `json:"candidate,omitempty"`
	IndexAsOf   *time.Time `json:"indexAsOf,omitempty"`
}

type Provider interface {
	Name() string
	Search(ctx context.Context, query string, limit int) ([]Candidate, error)
}

type MusicCatalog = musicbrainz.Searcher

type providerFailure struct {
	code   string
	status string
	err    error
}

func (e *providerFailure) Error() string { return e.err.Error() }
func (e *providerFailure) Unwrap() error { return e.err }

type Service struct {
	providers           map[string]Provider
	defaultProviders    []string
	musicCatalog        MusicCatalog
	metadataIndex       *metadataindex.Index
	sourceQualityJudge  SourceQualityJudge
	acousticBrainzHints AcousticBrainzHintSource
	titleJudge          TitleJudge
	titleJudgeTimeout   time.Duration
	titleCache          TitleCache
	overallTimeout      time.Duration
	perProviderTimeout  time.Duration
	soundCloudTimeout   time.Duration
}

type ServiceConfig struct {
	Providers          []Provider
	DefaultProviders   []string
	MusicCatalog       MusicCatalog
	MetadataIndex      *metadataindex.Index
	SourceQualityJudge SourceQualityJudge
	// AcousticBrainzHints reads the local AcousticBrainz cache table to attach
	// advisory ab_* candidate metadata (issue #400). A nil value disables hints
	// entirely and is the documented off state; hints never affect ranking,
	// selection, or downloads.
	AcousticBrainzHints AcousticBrainzHintSource
	// TitleJudge optionally settles artist and song order for search titles that
	// free evidence cannot. Nil leaves those titles as uploaded.
	TitleJudge                                TitleJudge
	TitleJudgeTimeout                         time.Duration
	TitleCache                                TitleCache
	OverallTimeout                            time.Duration
	PerProviderTimeout                        time.Duration
	SoundCloudTimeout                         time.Duration
	YouTubeMusicMetadataEnrichmentTimeout     time.Duration
	YouTubeMusicMetadataEnrichmentConcurrency int
}

const (
	// DefaultPerProviderTimeout bounds ordinary source providers. SoundCloud has
	// a separate budget because its remote search extractor has a slower tail.
	DefaultPerProviderTimeout = 8 * time.Second
	// DefaultSoundCloudTimeout gives the slower remote search extractor its own
	// budget without making every provider failure take longer to surface.
	DefaultSoundCloudTimeout = 12 * time.Second
	// DefaultOverallTimeout leaves explicit merge headroom after the slowest
	// provider while bounding the whole discovery request.
	DefaultOverallTimeout = 16 * time.Second

	// DefaultYouTubeMusicMetadataEnrichmentConcurrency bounds the follow-up
	// yt-dlp processes started after a flat YouTube Music Songs search. Search
	// itself remains one flat-playlist process; only returned music candidates
	// need individual metadata extraction.
	DefaultYouTubeMusicMetadataEnrichmentConcurrency = 6
	// MaxYouTubeMusicMetadataEnrichmentConcurrency prevents an operator typo
	// from creating more detail processes than the largest accepted result set.
	MaxYouTubeMusicMetadataEnrichmentConcurrency = 25
	// DefaultYouTubeMusicMetadataEnrichmentTimeout is a child budget within the
	// provider request. A stalled detail extraction must not consume the whole
	// discovery provider deadline after flat results are already available.
	DefaultYouTubeMusicMetadataEnrichmentTimeout = 5 * time.Second

	defaultYouTubeMusicMetadataEnrichmentAcquireTimeout = 750 * time.Millisecond
	defaultYTDLPCommandWaitDelay                        = time.Second
)

func NewService(cfg ServiceConfig) *Service {
	cfg = NormalizeServiceConfig(cfg)
	providers := make(map[string]Provider)
	for _, p := range cfg.Providers {
		providers[p.Name()] = p
	}
	defaults := cfg.DefaultProviders
	if len(defaults) == 0 {
		defaults = make([]string, 0, len(providers))
		for name := range providers {
			defaults = append(defaults, name)
		}
	}
	return &Service{
		providers:           providers,
		defaultProviders:    defaults,
		musicCatalog:        cfg.MusicCatalog,
		metadataIndex:       cfg.MetadataIndex,
		sourceQualityJudge:  cfg.SourceQualityJudge,
		acousticBrainzHints: cfg.AcousticBrainzHints,
		titleJudge:          cfg.TitleJudge,
		titleJudgeTimeout:   cfg.TitleJudgeTimeout,
		titleCache:          cfg.TitleCache,
		overallTimeout:      cfg.OverallTimeout,
		perProviderTimeout:  cfg.PerProviderTimeout,
		soundCloudTimeout:   cfg.SoundCloudTimeout,
	}
}

// NormalizeServiceConfig applies timeout defaults and keeps the overall request
// budget from ending before any provider's configured budget.
func NormalizeServiceConfig(cfg ServiceConfig) ServiceConfig {
	if cfg.TitleJudgeTimeout <= 0 {
		cfg.TitleJudgeTimeout = DefaultTitleJudgeTimeout
	}
	if cfg.OverallTimeout <= 0 {
		cfg.OverallTimeout = DefaultOverallTimeout
	}
	if cfg.PerProviderTimeout <= 0 {
		cfg.PerProviderTimeout = DefaultPerProviderTimeout
	}
	if hasProvider(cfg.Providers, "soundcloud") && cfg.SoundCloudTimeout <= 0 {
		cfg.SoundCloudTimeout = DefaultSoundCloudTimeout
	}
	if cfg.YouTubeMusicMetadataEnrichmentTimeout <= 0 {
		cfg.YouTubeMusicMetadataEnrichmentTimeout = DefaultYouTubeMusicMetadataEnrichmentTimeout
	}
	if cfg.YouTubeMusicMetadataEnrichmentTimeout > cfg.PerProviderTimeout {
		cfg.YouTubeMusicMetadataEnrichmentTimeout = cfg.PerProviderTimeout
	}
	if cfg.YouTubeMusicMetadataEnrichmentConcurrency <= 0 {
		cfg.YouTubeMusicMetadataEnrichmentConcurrency = DefaultYouTubeMusicMetadataEnrichmentConcurrency
	}
	if cfg.YouTubeMusicMetadataEnrichmentConcurrency > MaxYouTubeMusicMetadataEnrichmentConcurrency {
		cfg.YouTubeMusicMetadataEnrichmentConcurrency = MaxYouTubeMusicMetadataEnrichmentConcurrency
	}
	if cfg.OverallTimeout < cfg.PerProviderTimeout {
		cfg.OverallTimeout = cfg.PerProviderTimeout
	}
	if hasProvider(cfg.Providers, "soundcloud") && cfg.OverallTimeout < cfg.SoundCloudTimeout {
		cfg.OverallTimeout = cfg.SoundCloudTimeout
	}
	return cfg
}

func hasProvider(providers []Provider, name string) bool {
	for _, provider := range providers {
		if provider != nil && provider.Name() == name {
			return true
		}
	}
	return false
}

func NewDefaultService() *Service {
	return NewDefaultServiceWithConfig(ServiceConfig{})
}

func NewDefaultServiceWithCatalog(catalog MusicCatalog) *Service {
	return NewDefaultServiceWithConfig(ServiceConfig{MusicCatalog: catalog})
}

// NewDefaultServiceWithCatalogAndSourceQualityJudge installs an optional judge
// on the default source providers. A nil judge preserves deterministic ranking.
func NewDefaultServiceWithCatalogAndSourceQualityJudge(catalog MusicCatalog, judge SourceQualityJudge) *Service {
	return NewDefaultServiceWithConfig(ServiceConfig{MusicCatalog: catalog, SourceQualityJudge: judge})
}

// NewDefaultServiceWithConfig constructs the standard source provider set and
// applies the supplied service configuration, including request timeouts.
func NewDefaultServiceWithConfig(cfg ServiceConfig) *Service {
	providers := []Provider{
		newYouTubeProviderWithMetadataEnrichment(
			cfg.YouTubeMusicMetadataEnrichmentConcurrency,
			cfg.YouTubeMusicMetadataEnrichmentTimeout,
		),
		newRomajiProvider(
			NewYTDLPProvider("soundcloud", "scsearch", ""),
			NewYTDLPProvider("youtube", "ytsearch", "https://www.youtube.com/watch?v="),
		),
	}
	cfg.Providers = providers
	cfg.DefaultProviders = []string{"youtube", "soundcloud"}
	return NewService(cfg)
}

// NewYouTubeProvider searches both the ordinary YouTube video index and the
// YouTube Music songs surface. The latter is required because label-provided
// audio is not reliably present in ordinary video search results.
func NewYouTubeProvider() Provider {
	return newYouTubeProviderWithMetadataEnrichment(
		DefaultYouTubeMusicMetadataEnrichmentConcurrency,
		DefaultYouTubeMusicMetadataEnrichmentTimeout,
	)
}

func newYouTubeProviderWithMetadataEnrichment(concurrency int, timeout time.Duration) Provider {
	return newCombinedProvider("youtube", []Provider{
		NewYTDLPProvider("youtube", "ytsearch", "https://www.youtube.com/watch?v="),
		newYouTubeMusicProvider("youtube", concurrency, timeout),
	})
}

type sourceSearchOrder uint8

const (
	providerOrder sourceSearchOrder = iota
	queryPermalinkOrder
	sourceQualityOrder
)

// Search returns unranked results in provider and source order for internal
// callers. It does not infer a preferred source or invoke the quality judge.
func (s *Service) Search(ctx context.Context, query string, requested []string, limit int) SearchResponse {
	return s.search(ctx, query, requested, limit, providerOrder)
}

// SearchRanked is for explicit assist flows that ask for source-quality
// analysis. It may classify candidates and rank them across providers.
func (s *Service) SearchRanked(ctx context.Context, query string, requested []string, limit int) SearchResponse {
	return s.search(ctx, query, requested, limit, sourceQualityOrder)
}

func (s *Service) search(ctx context.Context, query string, requested []string, limit int, order sourceSearchOrder) SearchResponse {
	if limit <= 0 {
		limit = 10
	}
	if limit > 25 {
		limit = 25
	}
	sourceProviders, includeCatalog := s.resolveRequest(requested)
	ctx, cancel := context.WithTimeout(ctx, s.overallTimeout)
	defer cancel()
	raw := s.searchSourcesWithContext(ctx, query, sourceProviders, limit, order)
	results := raw.Results
	if order == queryPermalinkOrder {
		results = s.cleanTitles(ctx, results)
	}
	if order == sourceQualityOrder {
		results = rankSourceCandidatesWithJudge(ctx, query, results, s.sourceQualityJudge)
	}
	// Attach AcousticBrainz candidate hints after the strip so the strip cannot
	// remove a hint key, and before buildSections so sections carry the same
	// candidate metadata. This is the single attach site (issue #400).
	results = attachAcousticBrainzHints(ctx, s.acousticBrainzHints, stripSourceQualityInputMetadata(results))
	resp := SearchResponse{Query: query, Results: results, Sections: []SearchSection{}, Providers: raw.Providers}
	sections, catalogSummary := s.buildSections(ctx, query, limit, resp.Results, includeCatalog)
	resp.Sections = sections
	if catalogSummary != nil {
		resp.Providers = append(resp.Providers, *catalogSummary)
	}
	return resp
}

// SourceSearchResponse is the pre-ranking source-provider fanout result. It is
// intentionally separate from Search so private research callers can inspect a
// bounded candidate pool without running the deterministic or optional model
// ranking twice.
type SourceSearchResponse struct {
	Query     string            `json:"query"`
	Results   []Candidate       `json:"results"`
	Providers []ProviderSummary `json:"providers"`
	partial   bool              // Includes a failed search surface behind a successful provider.
}

// SearchSources reuses the normal provider fanout but deliberately excludes
// catalog lookups and ranking. Callers must not expose Candidate.SourceURL to
// untrusted consumers.
func (s *Service) SearchSources(ctx context.Context, query string, requested []string, limit int) SourceSearchResponse {
	if limit <= 0 {
		limit = 10
	}
	if limit > 25 {
		limit = 25
	}
	sourceProviders, _ := s.resolveRequest(requested)
	ctx, cancel := context.WithTimeout(ctx, s.overallTimeout)
	defer cancel()
	return s.searchSourcesWithContext(ctx, query, sourceProviders, limit, providerOrder)
}

func (s *Service) searchSourcesWithContext(ctx context.Context, query string, sourceProviders []string, limit int, order sourceSearchOrder) SourceSearchResponse {

	type result struct {
		provider string
		items    []Candidate
		err      error
		elapsed  time.Duration
		partial  bool
		refused  bool
	}
	ch := make(chan result, len(sourceProviders))
	var wg sync.WaitGroup
	for _, providerName := range sourceProviders {
		name := strings.TrimSpace(providerName)
		if name == "" {
			continue
		}
		p := s.providers[name]
		if p == nil {
			ch <- result{provider: name, err: &providerFailure{code: ErrProviderUnsupported, status: ProviderStatusUnsupported, err: fmt.Errorf("provider %s is not supported", name)}}
			continue
		}
		wg.Add(1)
		go func(p Provider) {
			defer wg.Done()
			start := time.Now()
			providerTimeout := s.perProviderTimeout
			if p.Name() == "soundcloud" {
				providerTimeout = s.soundCloudTimeout
			}
			providerCtx, providerCancel := context.WithTimeout(ctx, providerTimeout)
			defer providerCancel()
			res := result{provider: p.Name()}
			if combined, ok := p.(*combinedProvider); ok {
				res.items, res.partial, res.refused, res.err = combined.searchSurfaces(providerCtx, query, limit)
			} else {
				res.items, res.err = p.Search(providerCtx, query, limit)
			}
			res.elapsed = time.Since(start)
			ch <- res
		}(p)
	}
	go func() {
		wg.Wait()
		close(ch)
	}()

	resp := SourceSearchResponse{Query: query, Results: []Candidate{}, Providers: []ProviderSummary{}}
	providerItems := make(map[string][]Candidate, len(sourceProviders))
	for res := range ch {
		resp.partial = resp.partial || res.partial || res.err != nil
		summary := ProviderSummary{Provider: res.provider, ResultCount: len(res.items), ElapsedMs: res.elapsed.Milliseconds(), refused: res.refused}
		if res.err != nil {
			summary.Status = ProviderStatusFailed
			code := ErrProviderUnavailable
			if errors.Is(res.err, context.DeadlineExceeded) || errors.Is(res.err, context.Canceled) {
				code = ErrProviderTimeout
				summary.Status = ProviderStatusTimeout
			}
			var pf *providerFailure
			if errors.As(res.err, &pf) {
				code = pf.code
				summary.Status = pf.status
			}
			summary.Error = &ProviderError{Code: code, Message: res.err.Error()}
		} else {
			summary.Status = ProviderStatusOK
			providerItems[res.provider] = res.items
		}
		resp.Providers = append(resp.Providers, summary)
	}
	for _, providerName := range sourceProviders {
		items := providerItems[providerName]
		if order == queryPermalinkOrder {
			items = preferQueryPermalinkMatches(query, rankByQuery(query, items))
		}
		resp.Results = append(resp.Results, items...)
	}
	return resp
}

// preferQueryPermalinkMatches brings a full, multiword track slug match forward
// within its returned provider batch. It is lexical evidence only: it neither
// establishes a catalog recording match nor changes what can be previewed or added.
func preferQueryPermalinkMatches(query string, items []Candidate) []Candidate {
	query = normalizedTokenText(query)
	if len(items) < 2 || !strings.Contains(query, " ") {
		return items // Do not match opaque single-token paths (e.g. watch or a numeric ID).
	}
	var matches, others []Candidate
	for _, item := range items {
		if item.Downloadable {
			if key := preview.SourceKey(item.Provider, item.SourceURL); key != "" {
				u, err := url.Parse(key)
				if err == nil && normalizedTokenText(lastSegment(u.Path)) == query {
					matches = append(matches, item)
					continue
				}
			}
		}
		others = append(others, item)
	}
	if len(matches) == 0 {
		return items
	}
	return append(matches, others...)
}

// SearchCatalog is the agent gateway's provider-only read. Its evidence
// format cannot carry snapshot provenance. Only public searches opt in.
func (s *Service) SearchCatalog(ctx context.Context, query, kind string, limit int) ([]SearchItem, error) {
	if s.musicCatalog == nil {
		return nil, errors.New("music catalog is unavailable")
	}
	if limit <= 0 {
		limit = 10
	}
	if limit > 25 {
		limit = 25
	}
	if limit > 8 {
		limit = 8
	}
	switch kind {
	case "track":
		resp, err := s.musicCatalog.SearchTracks(ctx, query, limit, 0, false)
		return trackItems(resp), err
	case "artist":
		resp, err := s.musicCatalog.SearchArtists(ctx, query, limit, 0, false)
		return artistItems(resp), err
	case "album":
		resp, err := s.musicCatalog.SearchAlbums(ctx, query, limit, 0, false)
		return albumItems(resp), err
	default:
		return nil, fmt.Errorf("unsupported catalog kind %q", kind)
	}
}

func (s *Service) buildSections(ctx context.Context, query string, limit int, sourceCandidates []Candidate, includeCatalog bool) ([]SearchSection, *ProviderSummary) {
	sections := []SearchSection{}
	var catalogSummary *ProviderSummary
	if includeCatalog && s.musicCatalog != nil {
		tracks, artists, albums, summary := s.searchMusicCatalog(ctx, query, limit)
		catalogSummary = &summary
		if len(tracks) > 0 {
			sections = append(sections, SearchSection{Kind: "tracks", Title: "Songs", Items: tracks})
		}
		if len(artists) > 0 {
			sections = append(sections, SearchSection{Kind: "artists", Title: "Artists", Items: artists})
		}
		if len(albums) > 0 {
			sections = append(sections, SearchSection{Kind: "albums", Title: "Albums", Items: albums})
		}
	}
	if len(sourceCandidates) > 0 {
		items := make([]SearchItem, 0, len(sourceCandidates))
		for _, candidate := range sourceCandidates {
			candidateCopy := candidate
			items = append(items, SearchItem{
				Kind:       "source",
				ID:         candidate.CandidateID,
				Title:      candidate.Title,
				Subtitle:   candidateSubtitle(candidate),
				Artist:     candidate.Artist,
				DurationMs: candidate.DurationMs,
				Candidate:  &candidateCopy,
			})
		}
		sections = append(sections, SearchSection{Kind: "sources", Title: "Sources", Items: items})
	}
	return sections, catalogSummary
}

func (s *Service) searchMusicCatalog(ctx context.Context, query string, limit int) ([]SearchItem, []SearchItem, []SearchItem, ProviderSummary) {
	entityLimit := limit
	if entityLimit > 8 {
		entityLimit = 8
	}
	if entityLimit <= 0 {
		entityLimit = 8
	}
	summary := ProviderSummary{Provider: CatalogProvider, Status: ProviderStatusOK}
	start := time.Now()
	var failed, messages []string
	code := ErrProviderUnavailable
	recordFailure := func(section string, err error, earlier bool) {
		if err == nil && earlier {
			err = errors.New("showing earlier results")
		}
		if err == nil {
			return
		}
		failed = append(failed, section)
		messages = append(messages, section+": "+err.Error())
		if errors.Is(err, context.DeadlineExceeded) || errors.Is(err, context.Canceled) {
			code = ErrProviderTimeout
		}
	}

	public := NewPublicSearch(s.musicCatalog, s.metadataIndex)
	tracksResp, err := public.SearchTracks(ctx, query, entityLimit, 0, false)
	recordFailure("tracks", err, tracksResp != nil && tracksResp.Stale)
	artistsResp, err := public.SearchArtists(ctx, query, entityLimit, 0, false)
	recordFailure("artists", err, artistsResp != nil && artistsResp.Stale)
	albumsResp, err := public.SearchAlbums(ctx, query, entityLimit, 0, false)
	recordFailure("albums", err, albumsResp != nil && albumsResp.Stale)

	tracks := trackItems(tracksResp)
	artists := artistItems(artistsResp)
	albums := albumItems(albumsResp)
	summary.ResultCount = len(tracks) + len(artists) + len(albums)
	summary.ElapsedMs = time.Since(start).Milliseconds()
	if len(failed) > 0 {
		summary.Status = ProviderStatusFailed
		if code == ErrProviderTimeout {
			summary.Status = ProviderStatusTimeout
		}
		summary.Error = &ProviderError{Code: code, Message: strings.Join(messages, "; "), FailedSections: failed}
	}
	return tracks, artists, albums, summary
}

func trackItems(resp *musicbrainz.SearchResponse[musicbrainz.TrackResult]) []SearchItem {
	if resp == nil {
		return nil
	}
	items := make([]SearchItem, 0, len(resp.Results))
	for _, track := range resp.Results {
		items = append(items, SearchItem{Kind: "track", ID: track.MBID, Title: track.Title, Subtitle: joinParts(track.Artist, track.Album), Artist: track.Artist, ArtistMBID: track.ArtistMBID, Album: track.Album, AlbumMBID: track.AlbumMBID, DurationMs: track.Duration, ReleaseDate: track.ReleaseDate, Score: track.Score, IndexAsOf: resp.IndexAsOf})
	}
	if resp.IndexAsOf == nil {
		sortItems(items)
	}
	return items
}

func artistItems(resp *musicbrainz.SearchResponse[musicbrainz.ArtistResult]) []SearchItem {
	if resp == nil {
		return nil
	}
	items := make([]SearchItem, 0, len(resp.Results))
	for _, artist := range resp.Results {
		items = append(items, SearchItem{Kind: "artist", ID: artist.MBID, Title: artist.Name, Subtitle: joinParts(artist.Type, artist.Country, artist.Disambiguation), Score: artist.Score, IndexAsOf: resp.IndexAsOf})
	}
	if resp.IndexAsOf == nil {
		sortItems(items)
	}
	return items
}

func albumItems(resp *musicbrainz.SearchResponse[musicbrainz.AlbumResult]) []SearchItem {
	if resp == nil {
		return nil
	}
	items := make([]SearchItem, 0, len(resp.Results))
	for _, album := range resp.Results {
		items = append(items, SearchItem{Kind: "album", ID: album.MBID, Title: album.Title, Subtitle: joinParts(album.Artist, album.PrimaryType, album.ReleaseDate), Artist: album.Artist, ArtistMBID: album.ArtistMBID, ReleaseDate: album.ReleaseDate, Score: album.Score, IndexAsOf: resp.IndexAsOf})
	}
	if resp.IndexAsOf == nil {
		sortItems(items)
	}
	return items
}

func sortItems(items []SearchItem) {
	sort.SliceStable(items, func(i, j int) bool {
		if items[i].Score != items[j].Score {
			return items[i].Score > items[j].Score
		}
		return strings.ToLower(items[i].Title) < strings.ToLower(items[j].Title)
	})
}

func candidateSubtitle(candidate Candidate) string {
	return joinParts(firstNonEmpty(candidate.Artist, candidate.Uploader), candidate.Provider)
}

// stripSourceQualityInputMetadata removes large extractor fields after ranking.
// They are useful to classify a source but are not part of the mobile contract.
func stripSourceQualityInputMetadata(candidates []Candidate) []Candidate {
	for index := range candidates {
		if len(candidates[index].Metadata) == 0 {
			continue
		}
		metadata := make(map[string]interface{}, len(candidates[index].Metadata))
		for key, value := range candidates[index].Metadata {
			switch key {
			case "description", "tags", "categories":
				continue
			default:
				metadata[key] = value
			}
		}
		candidates[index].Metadata = metadata
	}
	return candidates
}

func joinParts(parts ...string) string {
	out := make([]string, 0, len(parts))
	for _, part := range parts {
		if trimmed := strings.TrimSpace(part); trimmed != "" {
			out = append(out, trimmed)
		}
	}
	return strings.Join(out, " • ")
}

// resolveRequest splits the requested entries into concrete source providers
// and a flag for whether the MusicBrainz catalog grouping should run. Callers
// opt into the catalog explicitly via CatalogProvider, so a provider-scoped,
// source-only request (e.g. providers=youtube) returns promptly without waiting
// on catalog lookups. An empty request falls back to the default providers and
// includes the catalog so the full grouped discovery experience is preserved.
func (s *Service) resolveRequest(requested []string) ([]string, bool) {
	trimmed := make([]string, 0, len(requested))
	for _, providerName := range requested {
		if name := strings.TrimSpace(providerName); name != "" {
			trimmed = append(trimmed, name)
		}
	}
	if len(trimmed) == 0 {
		return s.normalizeRequestedProviders(nil), true
	}

	includeCatalog := false
	seen := make(map[string]struct{}, len(trimmed))
	sources := make([]string, 0, len(trimmed))
	for _, name := range trimmed {
		if strings.EqualFold(name, CatalogProvider) {
			includeCatalog = true
			continue
		}
		if _, ok := seen[name]; ok {
			continue
		}
		seen[name] = struct{}{}
		sources = append(sources, name)
	}
	return sources, includeCatalog
}

func (s *Service) normalizeRequestedProviders(requested []string) []string {
	if len(requested) == 0 {
		requested = s.defaultProviders
	}
	seen := make(map[string]struct{}, len(requested))
	normalized := make([]string, 0, len(requested))
	for _, providerName := range requested {
		name := strings.TrimSpace(providerName)
		if name == "" {
			continue
		}
		if _, ok := seen[name]; ok {
			continue
		}
		seen[name] = struct{}{}
		normalized = append(normalized, name)
	}
	return normalized
}

type Handlers struct {
	service        *Service
	resolver       *URLResolver
	assist         *AssistService
	selectionStore sourceSelectionStore
}

type sourceSelectionStore interface {
	CreateSession(context.Context, *db.SourceSelectionSession) error
}

// NewHandlers builds discovery handlers with a disabled-but-functional assist
// service: the direct-URL assist path still resolves user-pasted links without a
// model, and non-URL prompts return a disabled envelope. Use NewHandlersWithAssist
// to enable the model-driven assist path.
func NewHandlers(service *Service) *Handlers {
	return NewHandlersWithAssist(service, nil)
}

// NewHandlersWithAssist builds discovery handlers wired to the given assist
// service (typically model-enabled). A nil assist falls back to a
// disabled-but-functional service that still resolves direct URLs without a
// model. One resolver is shared between the resolve-url endpoint and the assist
// service so both validate pasted URLs identically; a future custom validator
// registry then applies to both at once.
func NewHandlersWithAssist(service *Service, assist *AssistService) *Handlers {
	return NewHandlersWithAssistAndSelectionStore(service, assist, nil)
}

// NewHandlersWithAssistAndSelectionStore wires the server-owned source
// selection session store. A nil store intentionally leaves discovery disabled
// for legacy embeddings rather than returning un-gated candidates.
func NewHandlersWithAssistAndSelectionStore(service *Service, assist *AssistService, selectionStore sourceSelectionStore) *Handlers {
	resolver := NewURLResolver(nil)
	if assist == nil {
		assist = NewAssistService(AssistConfig{Search: service})
	}
	assist.resolver = resolver
	return &Handlers{
		service:        service,
		resolver:       resolver,
		assist:         assist,
		selectionStore: selectionStore,
	}
}

func (h *Handlers) Search(w http.ResponseWriter, r *http.Request) {
	userCtx := auth.GetUserFromContext(r.Context())
	query := strings.TrimSpace(r.URL.Query().Get("q"))
	if query == "" {
		writeError(w, http.StatusBadRequest, "INVALID_QUERY", "q is required")
		return
	}
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	providers := splitCSV(r.URL.Query().Get("providers"))
	resp := h.service.search(r.Context(), query, providers, limit, queryPermalinkOrder)
	if len(resp.Providers) == 0 {
		writeError(w, http.StatusBadRequest, "NO_PROVIDERS", "no discovery providers can be attempted")
		return
	}
	if userCtx != nil && !h.persistSelection(w, r, userCtx.UserID, &resp, "discovery_search") {
		return
	}
	results := make([]searchResult, len(resp.Results))
	for i, candidate := range resp.Results {
		results[i] = searchResult{Candidate: candidate, PreviewSourceURL: preview.SourceKey(candidate.Provider, candidate.SourceURL)}
	}
	writeJSON(w, http.StatusOK, searchHTTPResponse{SearchResponse: resp, Results: results})
}

const sourceSelectionSessionTTL = 15 * time.Minute

func (h *Handlers) persistSelection(w http.ResponseWriter, r *http.Request, userID uuid.UUID, response *SearchResponse, selectionContext string) bool {
	if len(response.Results) == 0 {
		response.SelectionRequired = false
		return true
	}
	if h.selectionStore == nil {
		writeError(w, http.StatusServiceUnavailable, "SOURCE_SELECTION_UNAVAILABLE", "source selection persistence is unavailable")
		return false
	}
	snapshot, err := json.Marshal(response.Results)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to persist source selection")
		return false
	}
	expiresAt := time.Now().Add(sourceSelectionSessionTTL)
	session := &db.SourceSelectionSession{UserID: userID, Query: response.Query, Context: selectionContext, Candidates: snapshot, ExpiresAt: expiresAt}
	if err := h.selectionStore.CreateSession(r.Context(), session); err != nil {
		writeError(w, http.StatusInternalServerError, "SOURCE_SELECTION_PERSISTENCE_FAILED", "failed to persist source selection")
		return false
	}
	response.SelectionRequired = true
	response.SelectionSessionID = session.ID.String()
	response.RecommendedCandidateID = ""
	response.SelectionExpiresAt = &session.ExpiresAt
	return true
}

func splitCSV(value string) []string {
	if strings.TrimSpace(value) == "" {
		return nil
	}
	parts := strings.Split(value, ",")
	out := make([]string, 0, len(parts))
	for _, part := range parts {
		if trimmed := strings.TrimSpace(part); trimmed != "" {
			out = append(out, trimmed)
		}
	}
	return out
}

func writeJSON(w http.ResponseWriter, status int, data interface{}) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(data)
}

func writeError(w http.ResponseWriter, status int, code, message string) {
	writeJSON(w, status, map[string]interface{}{"code": code, "message": message})
}

// YTDLPProvider shells out to yt-dlp for local dogfood discovery. If yt-dlp is
// not installed, the provider fails in isolation instead of breaking the API.
type YTDLPProvider struct {
	name                      string
	prefix                    string
	urlPrefix                 string
	music                     bool
	commandRunner             ytdlpCommandRunner
	metadataEnrichmentTimeout time.Duration
	metadataAcquireTimeout    time.Duration
	metadataEnrichmentSlots   chan struct{}
}

// ytdlpCommandRunner is the process boundary used by yt-dlp discovery. It
// makes metadata enrichment deterministic to test without network access or a
// local yt-dlp installation.
type ytdlpCommandRunner func(ctx context.Context, args []string) ([]byte, error)

func NewYTDLPProvider(name, prefix, urlPrefix string) *YTDLPProvider {
	return &YTDLPProvider{name: name, prefix: prefix, urlPrefix: urlPrefix,
		metadataEnrichmentSlots: make(chan struct{}, DefaultYouTubeMusicMetadataEnrichmentConcurrency)}
}

// NewYouTubeMusicProvider queries yt-dlp's YouTube Music songs surface. It
// intentionally keeps the canonical youtube provider name so resolver, queue,
// and downloader handling remain identical to ordinary YouTube candidates.
func NewYouTubeMusicProvider(name string) *YTDLPProvider {
	return newYouTubeMusicProvider(
		name,
		DefaultYouTubeMusicMetadataEnrichmentConcurrency,
		DefaultYouTubeMusicMetadataEnrichmentTimeout,
	)
}

func newYouTubeMusicProvider(name string, concurrency int, timeout time.Duration) *YTDLPProvider {
	if concurrency <= 0 {
		concurrency = DefaultYouTubeMusicMetadataEnrichmentConcurrency
	}
	if concurrency > MaxYouTubeMusicMetadataEnrichmentConcurrency {
		concurrency = MaxYouTubeMusicMetadataEnrichmentConcurrency
	}
	if timeout <= 0 {
		timeout = DefaultYouTubeMusicMetadataEnrichmentTimeout
	}
	return &YTDLPProvider{
		name:                      name,
		music:                     true,
		urlPrefix:                 "https://www.youtube.com/watch?v=",
		metadataEnrichmentTimeout: timeout,
		metadataAcquireTimeout:    defaultYouTubeMusicMetadataEnrichmentAcquireTimeout,
		metadataEnrichmentSlots:   make(chan struct{}, concurrency),
	}
}

func newYouTubeMusicProviderWithCommandRunner(name string, runner ytdlpCommandRunner) *YTDLPProvider {
	provider := NewYouTubeMusicProvider(name)
	provider.commandRunner = runner
	return provider
}

func (p *YTDLPProvider) Name() string { return p.name }

func (p *YTDLPProvider) Search(ctx context.Context, query string, limit int) ([]Candidate, error) {
	if p.commandRunner == nil {
		if _, err := exec.LookPath("yt-dlp"); err != nil {
			return nil, &providerFailure{code: ErrProviderDisabled, status: ProviderStatusDisabled, err: fmt.Errorf("yt-dlp is not installed for provider %s: %w", p.name, err)}
		}
	}
	out, err := p.runCommand(ctx, p.commandArgs(query, limit))
	if err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, &providerFailure{code: ErrProviderBadResponse, status: ProviderStatusFailed, err: fmt.Errorf("yt-dlp search failed for %s: %w", p.name, err)}
	}
	items := p.candidatesFromOutput(string(out), limit)
	if !p.music {
		return items, nil
	}
	return p.enrichYouTubeMusicCandidates(ctx, items)
}

func (p *YTDLPProvider) runCommand(ctx context.Context, args []string) ([]byte, error) {
	if p.commandRunner != nil {
		return p.commandRunner(ctx, args)
	}
	cmd := exec.CommandContext(ctx, "yt-dlp", args...)
	// CommandContext kills yt-dlp when its budget expires. WaitDelay also bounds
	// pipe cleanup when a helper process inherited stdout and outlives yt-dlp.
	cmd.WaitDelay = defaultYTDLPCommandWaitDelay
	out, err := cmd.Output()
	var exit *exec.ExitError
	if errors.As(err, &exit) && botRefusal.Match(exit.Stderr) {
		err = fmt.Errorf("%w: %w", errProviderRefused, err)
	}
	return out, err
}

// errProviderRefused means YouTube takes this server for a bot. That is an
// outage: it says nothing about the upload or about what a search would find.
var (
	errProviderRefused = errors.New("the provider refused this server as a bot")
	botRefusal         = regexp.MustCompile(`(?m)^ERROR: .*Sign in to confirm you.{1,3}re not a bot`)
)

func (p *YTDLPProvider) metadataCommandArgs(sourceURL string) []string {
	return []string{"--no-playlist", "--dump-single-json", "--skip-download", "--", sourceURL}
}

// enrichYouTubeMusicCandidates fills in detail omitted by --flat-playlist.
// This is deliberately best-effort: each failed or canceled detail process
// leaves that exact flat candidate in its original result position. If YouTube
// refused a read, the candidates come with errProviderRefused.
func (p *YTDLPProvider) enrichYouTubeMusicCandidates(ctx context.Context, candidates []Candidate) ([]Candidate, error) {
	if len(candidates) == 0 || ctx.Err() != nil {
		return candidates, nil
	}
	budget := p.metadataEnrichmentTimeout
	if budget <= 0 {
		budget = DefaultYouTubeMusicMetadataEnrichmentTimeout
	}
	enrichmentCtx, cancel := context.WithTimeout(ctx, budget)
	defer cancel()
	items := append([]Candidate(nil), candidates...)
	// The provider instance is shared by the service, so these slots bound
	// detail-process load across concurrent searches rather than per request.
	semaphore := p.metadataEnrichmentSlots
	if semaphore == nil {
		semaphore = make(chan struct{}, DefaultYouTubeMusicMetadataEnrichmentConcurrency)
	}
	acquireTimeout := p.metadataAcquireTimeout
	if acquireTimeout <= 0 {
		acquireTimeout = defaultYouTubeMusicMetadataEnrichmentAcquireTimeout
	}
	var wg sync.WaitGroup
	var ownedSlots atomic.Int32
	var refused atomic.Bool
launchCandidates:
	for index := range items {
		if enrichmentCtx.Err() != nil {
			break
		}
		if strings.TrimSpace(items[index].SourceID) == "" {
			continue
		}
		acquired := false
		for !acquired {
			hadOwnedSlot := ownedSlots.Load() > 0
			acquireTimer := time.NewTimer(acquireTimeout)
			select {
			case semaphore <- struct{}{}:
				acquireTimer.Stop()
				acquired = true
			case <-enrichmentCtx.Done():
				acquireTimer.Stop()
				break launchCandidates
			case <-acquireTimer.C:
				if !hadOwnedSlot {
					// Another request owns all process slots. Return flat fallbacks
					// promptly instead of waiting through the whole child budget.
					break launchCandidates
				}
				// This request had work running when the wait began. Recheck ownership
				// before deciding whether contention now belongs to another request.
			}
		}
		if enrichmentCtx.Err() != nil {
			<-semaphore
			break launchCandidates
		}
		ownedSlots.Add(1)
		wg.Add(1)
		go func(index int) {
			defer wg.Done()
			defer func() {
				<-semaphore
				ownedSlots.Add(-1)
			}()
			enriched, err := p.enrichYouTubeMusicCandidate(enrichmentCtx, items[index])
			if err == nil {
				items[index] = enriched
			} else if errors.Is(err, errProviderRefused) {
				refused.Store(true)
			}
		}(index)
	}
	wg.Wait()
	if refused.Load() {
		return items, errProviderRefused
	}
	return items, nil
}

func (p *YTDLPProvider) enrichYouTubeMusicCandidate(ctx context.Context, candidate Candidate) (Candidate, error) {
	if strings.TrimSpace(candidate.SourceID) == "" {
		return candidate, errors.New("source ID is required for metadata enrichment")
	}
	sourceURL := strings.TrimSpace(candidate.SourceURL)
	if sourceURL == "" {
		return candidate, errors.New("source URL is required for metadata enrichment")
	}
	parsedSourceURL, err := url.Parse(sourceURL)
	if err != nil || parsedSourceURL.Host == "" || (strings.ToLower(parsedSourceURL.Scheme) != "http" && strings.ToLower(parsedSourceURL.Scheme) != "https") {
		return candidate, errors.New("source URL must use http or https for metadata enrichment")
	}
	out, err := p.runCommand(ctx, p.metadataCommandArgs(sourceURL))
	if err != nil {
		return candidate, err
	}
	details := p.candidatesFromOutput(string(out), 1)
	if len(details) == 0 {
		return candidate, errors.New("yt-dlp metadata enrichment returned no candidate")
	}
	detail := details[0]
	if detail.SourceID != candidate.SourceID {
		return candidate, errors.New("yt-dlp metadata enrichment returned a different source ID")
	}
	if value := strings.TrimSpace(detail.Artist); value != "" {
		candidate.Artist = value
	}
	if value := strings.TrimSpace(detail.Uploader); value != "" {
		candidate.Uploader = value
	}
	if detail.DurationMs > 0 {
		candidate.DurationMs = detail.DurationMs
	}
	if value := strings.TrimSpace(detail.ThumbnailURL); value != "" {
		candidate.ThumbnailURL = value
	}
	metadata := make(map[string]interface{}, len(candidate.Metadata)+len(detail.Metadata))
	for key, value := range candidate.Metadata {
		metadata[key] = value
	}
	for key, value := range detail.Metadata {
		if key != "discoverySurface" {
			metadata[key] = value
		}
	}
	candidate.Metadata = metadata
	return candidate, nil
}

// candidateThumbnailURL prefers the largest thumbnail no taller than 480px so
// mobile clients are not handed a full-resolution cover after detail hydration.
// If only oversized images exist, it chooses the smallest one available.
func candidateThumbnailURL(raw map[string]interface{}) string {
	direct := stringValue(raw, "thumbnail")
	entries, ok := raw["thumbnails"].([]interface{})
	if !ok {
		return direct
	}
	var best, smallestOversized, unmeasured string
	var bestHeight, smallestOversizedHeight float64
	for _, entry := range entries {
		item, ok := entry.(map[string]interface{})
		if !ok {
			continue
		}
		thumbnailURL := stringValue(item, "url")
		if thumbnailURL == "" {
			continue
		}
		height := floatValue(item, "height")
		if height > 0 && height <= 480 && height >= bestHeight {
			best, bestHeight = thumbnailURL, height
		}
		if height > 480 && (smallestOversized == "" || height < smallestOversizedHeight) {
			smallestOversized, smallestOversizedHeight = thumbnailURL, height
		}
		if height <= 0 && unmeasured == "" {
			unmeasured = thumbnailURL
		}
	}
	if best != "" {
		return best
	}
	if smallestOversized != "" {
		return smallestOversized
	}
	if direct != "" {
		return direct
	}
	return unmeasured
}

func (p *YTDLPProvider) candidatesFromOutput(output string, limit int) []Candidate {
	lines := strings.Split(strings.TrimSpace(output), "\n")
	items := make([]Candidate, 0, len(lines))
	for _, line := range lines {
		if len(items) >= limit {
			break
		}
		if strings.TrimSpace(line) == "" {
			continue
		}
		var raw map[string]interface{}
		if err := json.Unmarshal([]byte(line), &raw); err != nil {
			continue
		}
		id := stringValue(raw, "id")
		sourceURL := stringValue(raw, "webpage_url")
		if sourceURL == "" {
			sourceURL = stringValue(raw, "url")
		}
		if !strings.HasPrefix(sourceURL, "http") && p.urlPrefix != "" && id != "" {
			sourceURL = p.urlPrefix + id
		}
		title := stringValue(raw, "title")
		metadata := ytdlpCandidateMetadata(raw, p.name, p.music)
		items = append(items, Candidate{
			CandidateID:  buildCandidateID(p.name, id, sourceURL),
			Provider:     p.name,
			SourceID:     id,
			SourceURL:    sourceURL,
			Title:        title,
			Artist:       firstNonEmpty(stringValue(raw, "artist"), stringValue(raw, "creator")),
			Uploader:     stringValue(raw, "uploader"),
			DurationMs:   int(floatValue(raw, "duration") * 1000),
			ThumbnailURL: candidateThumbnailURL(raw),
			Downloadable: sourceURL != "",
			Playable:     false,
			Metadata:     metadata,
		})
	}
	return items
}

func (p *YTDLPProvider) searchArg(query string, limit int) string {
	if p.music {
		musicURL := &url.URL{Scheme: "https", Host: "music.youtube.com", Path: "/search"}
		values := musicURL.Query()
		values.Set("q", query)
		musicURL.RawQuery = values.Encode()
		musicURL.Fragment = "songs"
		return musicURL.String()
	}
	return fmt.Sprintf("%s%d:%s", p.prefix, limit, query)
}

func (p *YTDLPProvider) commandArgs(query string, limit int) []string {
	// Search surfaces expose a playlist-like result set. Flattening it prevents
	// yt-dlp from resolving every result's full watch metadata before discovery
	// can rank candidates under the provider deadline.
	return []string{"--flat-playlist", "--playlist-end", strconv.Itoa(limit), "--dump-json", "--skip-download", p.searchArg(query, limit)}
}

func ytdlpCandidateMetadata(raw map[string]interface{}, provider string, music bool) map[string]interface{} {
	metadata := map[string]interface{}{"providerRawType": stringValue(raw, "_type")}
	if music {
		metadata["discoverySurface"] = "youtube_music_songs"
	} else if provider == "youtube" {
		metadata["discoverySurface"] = "youtube_search"
	} else {
		metadata["discoverySurface"] = provider + "_search"
	}
	for _, key := range []string{"description", "track", "album", "artist", "label", "release_date", "release_year", "channel", "channel_id", "uploader_id", "categories", "tags"} {
		if value, ok := raw[key]; ok && value != nil {
			metadata[key] = value
		}
	}
	return metadata
}

// combinedProvider keeps one public provider identity while acquiring multiple
// independent surfaces. It returns successes even when one surface fails.
type combinedProvider struct {
	name      string
	providers []Provider
}

func newCombinedProvider(name string, providers []Provider) *combinedProvider {
	return &combinedProvider{name: name, providers: providers}
}

func (p *combinedProvider) Name() string { return p.name }

func (p *combinedProvider) Search(ctx context.Context, query string, limit int) ([]Candidate, error) {
	items, _, _, err := p.searchSurfaces(ctx, query, limit)
	return items, err
}

// searchSurfaces reports partial when a surface returned nothing but an error, and
// refused when the provider turned this server away for any part of the search.
func (p *combinedProvider) searchSurfaces(ctx context.Context, query string, limit int) (items []Candidate, partial, refused bool, err error) {
	type result struct {
		items []Candidate
		err   error
	}
	results := make([]result, len(p.providers))
	var wg sync.WaitGroup
	for index, provider := range p.providers {
		wg.Add(1)
		go func(index int, provider Provider) {
			defer wg.Done()
			items, err := provider.Search(ctx, query, limit)
			results[index] = result{items: items, err: err}
		}(index, provider)
	}
	wg.Wait()

	items = make([]Candidate, 0, limit*len(p.providers))
	seen := make(map[string]int)
	var errs []string
	for _, result := range results {
		refused = refused || errors.Is(result.err, errProviderRefused)
		if result.err != nil && len(result.items) == 0 {
			errs = append(errs, result.err.Error())
			continue
		}
		for _, candidate := range result.items {
			key := candidate.CandidateID
			if key == "" {
				key = candidate.SourceURL
			}
			if existingIndex, ok := seen[key]; ok {
				items[existingIndex] = mergeDuplicateCandidate(items[existingIndex], candidate)
				continue
			}
			seen[key] = len(items)
			items = append(items, candidate)
		}
	}
	if len(items) == 0 && len(errs) > 0 {
		return nil, true, refused, &providerFailure{code: ErrProviderBadResponse, status: ProviderStatusFailed, err: fmt.Errorf("all %s search surfaces failed: %s", p.name, strings.Join(errs, "; "))}
	}
	return items, len(errs) > 0, refused, nil
}

// mergeDuplicateCandidate keeps first-seen ordering and stable source identity,
// while preferring hydrated YouTube Music details over a sparse ytsearch row.
func mergeDuplicateCandidate(existing, incoming Candidate) Candidate {
	preferred, fallback := existing, incoming
	existingMusic := strings.EqualFold(metadataStringValue(existing.Metadata, "discoverySurface"), "youtube_music_songs")
	incomingMusic := strings.EqualFold(metadataStringValue(incoming.Metadata, "discoverySurface"), "youtube_music_songs")
	if incomingMusic && !existingMusic {
		preferred, fallback = incoming, existing
	}

	merged := preferred
	merged.CandidateID = firstNonEmpty(existing.CandidateID, incoming.CandidateID)
	merged.Provider = firstNonEmpty(existing.Provider, incoming.Provider)
	merged.SourceID = firstNonEmpty(existing.SourceID, incoming.SourceID)
	merged.SourceURL = firstNonEmpty(existing.SourceURL, incoming.SourceURL)
	merged.Title = firstNonEmpty(merged.Title, fallback.Title)
	merged.Artist = firstNonEmpty(merged.Artist, fallback.Artist)
	merged.Uploader = firstNonEmpty(merged.Uploader, fallback.Uploader)
	if merged.DurationMs <= 0 {
		merged.DurationMs = fallback.DurationMs
	}
	merged.ThumbnailURL = firstNonEmpty(merged.ThumbnailURL, fallback.ThumbnailURL)
	merged.Downloadable = merged.Downloadable || fallback.Downloadable
	merged.Playable = merged.Playable || fallback.Playable
	if merged.Explicit == nil {
		merged.Explicit = fallback.Explicit
	}
	metadata := make(map[string]interface{}, len(preferred.Metadata)+len(fallback.Metadata))
	for key, value := range fallback.Metadata {
		metadata[key] = value
	}
	for key, value := range preferred.Metadata {
		metadata[key] = value
	}
	fallbackTitle := strings.TrimSpace(fallback.Title)
	preferredTitle := strings.TrimSpace(preferred.Title)
	if fallbackTitle != "" && preferredTitle != fallbackTitle && metadataStringValue(metadata, "duplicateSurfaceTitle") == "" {
		// Preserve the alternate surface title without feeding ordinary-video
		// wording back into source-quality classification.
		metadata["duplicateSurfaceTitle"] = fallback.Title
	}
	merged.Metadata = metadata
	return merged
}

func stringValue(raw map[string]interface{}, key string) string {
	if v, ok := raw[key].(string); ok {
		return v
	}
	return ""
}

func floatValue(raw map[string]interface{}, key string) float64 {
	switch v := raw[key].(type) {
	case float64:
		return v
	case int:
		return float64(v)
	default:
		return 0
	}
}

func firstNonEmpty(values ...string) string {
	for _, value := range values {
		if value != "" {
			return value
		}
	}
	return ""
}

// buildCandidateID derives the stable candidate identifier shared by source
// search results and the direct-URL resolver. Keeping one format means both
// paths dedupe consistently in the queue and library. It prefers the source ID
// and falls back to the source URL when the provider yields no ID.
func buildCandidateID(provider, sourceID, sourceURL string) string {
	if sourceID != "" {
		return provider + ":" + sourceID
	}
	return provider + ":" + sourceURL
}
