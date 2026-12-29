package musicbrainz

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"sync"
	"time"

	"github.com/openmusicplayer/backend/internal/cache"
	apperrors "github.com/openmusicplayer/backend/internal/errors"
	"github.com/openmusicplayer/backend/internal/logger"
)

const (
	baseURL          = "https://musicbrainz.org/ws/2"
	coverArtURL      = "https://coverartarchive.org"
	userAgent        = "OpenMusicPlayer/1.0.0 (https://github.com/openmusicplayer)"
	searchTTL        = 24 * time.Hour
	entityLookupTTL  = 7 * 24 * time.Hour
	defaultLimit     = 20
	maxLimit         = 100
	maxArtistCredits = 100
)

// ErrNotFound is returned when a resource is not found
var ErrNotFound = fmt.Errorf("not found")

// ErrSearchRejected is not an outage. A different search engine must not turn
// a rejected provider query into a successful result.
var ErrSearchRejected = errors.New("MusicBrainz API rejected the request")

type Client struct {
	httpClient         *http.Client
	cache              *cache.Cache
	requestsMu         sync.Mutex
	requests           map[string]*inflightRequest
	localTransportOnce sync.Once
	localTransport     http.RoundTripper
}

func NewClient(cache *cache.Cache) *Client {
	return NewClientWithTransport(cache, nil)
}

// NewClientWithTransport configures the ordinary metadata transport. Use nil
// for the default client. Private Enrich accepts only transports that can be
// confined to HTTP/1 or that explicitly own the private RoundTrip contract.
// Configure the transport before first use; do not mutate it concurrently.
func NewClientWithTransport(cache *cache.Cache, transport http.RoundTripper) *Client {
	return &Client{
		httpClient: &http.Client{
			Timeout:   30 * time.Second,
			Transport: transport,
		},
		cache: cache,
	}
}

func (c *Client) cacheGet(ctx context.Context, key string) (string, bool) {
	if c.cache == nil {
		return "", false
	}
	if interactiveCatalogRead(ctx) {
		return c.cache.Interactive().Get(ctx, key)
	}
	return c.cache.Get(ctx, key)
}

func (c *Client) cacheSet(ctx context.Context, key string, value string, ttl time.Duration) {
	if c.cache == nil {
		return
	}
	if interactiveCatalogRead(ctx) {
		_ = c.cache.Interactive().Set(ctx, key, value, ttl)
		return
	}
	_ = c.cache.Set(ctx, key, value, ttl)
}

// Search result types
// ArtistCredit retains canonical artist identity, not the credited alias.
// MBID stays a string consistently with the other provider DTOs. Consumers
// must validate IDs before treating them as identities in their own domain.
type ArtistCredit struct {
	MBID string `json:"mbid"`
	Name string `json:"name"`
}

type TrackResult struct {
	MBID             string `json:"mbid"`
	Title            string `json:"title"`
	Artist           string `json:"artist,omitempty"`
	ArtistMBID       string `json:"artistMbid,omitempty"`
	Album            string `json:"album,omitempty"`
	AlbumMBID        string `json:"albumMbid,omitempty"` // Release-group ID for legacy callers.
	ReleaseID        string `json:"releaseId,omitempty"` // Concrete release ID; use this for Cover Art Archive.
	ReleaseGroupMBID string `json:"releaseGroupMbid,omitempty"`
	CoverArtURL      string `json:"coverArtUrl,omitempty"`
	Duration         int    `json:"duration,omitempty"`
	TrackNumber      int    `json:"trackNumber,omitempty"`
	ReleaseDate      string `json:"releaseDate,omitempty"`
	// FirstReleaseDate is recording-level evidence, not the selected edition's
	// ReleaseDate. Preserve partial/invalid dates verbatim; eligibility is not
	// a provider conversion concern.
	FirstReleaseDate       string         `json:"firstReleaseDate,omitempty"`
	ArtistCredits          []ArtistCredit `json:"artistCredits,omitempty"`
	ArtistCreditsTruncated bool           `json:"artistCreditsTruncated,omitempty"`
	Score                  int            `json:"score"`
}

type ArtistResult struct {
	MBID           string `json:"mbid"`
	Name           string `json:"name"`
	SortName       string `json:"sortName,omitempty"`
	Type           string `json:"type,omitempty"`
	Country        string `json:"country,omitempty"`
	Disambiguation string `json:"disambiguation,omitempty"`
	Score          int    `json:"score"`
}

type AlbumResult struct {
	MBID           string   `json:"mbid"`
	Title          string   `json:"title"`
	Artist         string   `json:"artist,omitempty"`
	ArtistMBID     string   `json:"artistMbid,omitempty"`
	ReleaseDate    string   `json:"releaseDate,omitempty"`
	PrimaryType    string   `json:"primaryType,omitempty"`
	SecondaryTypes []string `json:"secondaryTypes,omitempty"`
	TrackCount     int      `json:"trackCount,omitempty"`
	Score          int      `json:"score"`
}

type SearchResponse[T any] struct {
	Results   []T        `json:"results"`
	Total     int        `json:"total"`
	Limit     int        `json:"limit"`
	Offset    int        `json:"offset"`
	Stale     bool       `json:"stale,omitempty"`
	IndexAsOf *time.Time `json:"indexAsOf,omitempty"`
	Truncated bool       `json:"truncated,omitempty"`
}

// Browse types (for detailed lookups)
type Artist struct {
	ID             string    `json:"id"`
	Name           string    `json:"name"`
	SortName       string    `json:"sortName,omitempty"`
	Type           string    `json:"type,omitempty"`
	Country        string    `json:"country,omitempty"`
	Disambiguation string    `json:"disambiguation,omitempty"`
	BeginDate      string    `json:"beginDate,omitempty"`
	EndDate        string    `json:"endDate,omitempty"`
	Releases       []Release `json:"releases,omitempty"`
}

type Release struct {
	ID          string  `json:"id"`
	Title       string  `json:"title"`
	Artist      string  `json:"artist,omitempty"`
	ArtistID    string  `json:"artistId,omitempty"`
	Date        string  `json:"date,omitempty"`
	Country     string  `json:"country,omitempty"`
	TrackCount  int     `json:"trackCount,omitempty"`
	CoverArtURL string  `json:"coverArtUrl,omitempty"`
	Tracks      []Track `json:"tracks,omitempty"`
}

type Track struct {
	ID           string `json:"id"`
	Title        string `json:"title"`
	Artist       string `json:"artist,omitempty"`
	ArtistID     string `json:"artistId,omitempty"`
	Album        string `json:"album,omitempty"`
	AlbumID      string `json:"albumId,omitempty"`
	Duration     int    `json:"duration,omitempty"`
	Position     int    `json:"position,omitempty"`
	InLibrary    bool   `json:"inLibrary"`
	Downloadable bool   `json:"downloadable"`
}

// MusicBrainz API response types
type mbRecordingResponse struct {
	Created    string `json:"created"`
	Count      int    `json:"count"`
	Offset     int    `json:"offset"`
	Recordings []struct {
		ID               string `json:"id"`
		FirstReleaseDate string `json:"first-release-date"`
		Score            int    `json:"score"`
		Title            string `json:"title"`
		Length           int    `json:"length"`
		ArtistCredit     []struct {
			Artist struct {
				ID   string `json:"id"`
				Name string `json:"name"`
			} `json:"artist"`
		} `json:"artist-credit"`
		Releases []struct {
			ID           string `json:"id"`
			Title        string `json:"title"`
			Date         string `json:"date"`
			TrackCount   int    `json:"track-count"`
			ReleaseGroup struct {
				ID string `json:"id"`
			} `json:"release-group"`
			Media []struct {
				Position   int `json:"position"`
				TrackCount int `json:"track-count"`
				Tracks     []struct {
					Position int    `json:"position"`
					Number   string `json:"number"`
				} `json:"tracks"`
			} `json:"media"`
		} `json:"releases"`
	} `json:"recordings"`
}

type mbArtistResponse struct {
	Created string `json:"created"`
	Count   int    `json:"count"`
	Offset  int    `json:"offset"`
	Artists []struct {
		ID             string `json:"id"`
		Score          int    `json:"score"`
		Name           string `json:"name"`
		SortName       string `json:"sort-name"`
		Type           string `json:"type"`
		Country        string `json:"country"`
		Disambiguation string `json:"disambiguation"`
	} `json:"artists"`
}

type mbReleaseGroupResponse struct {
	Created       string `json:"created"`
	Count         int    `json:"count"`
	Offset        int    `json:"offset"`
	ReleaseGroups []struct {
		ID               string   `json:"id"`
		Score            int      `json:"score"`
		Title            string   `json:"title"`
		PrimaryType      string   `json:"primary-type"`
		SecondaryTypes   []string `json:"secondary-types"`
		FirstReleaseDate string   `json:"first-release-date"`
		ArtistCredit     []struct {
			Artist struct {
				ID   string `json:"id"`
				Name string `json:"name"`
			} `json:"artist"`
		} `json:"artist-credit"`
		Releases []struct {
			TrackCount int `json:"track-count"`
		} `json:"releases"`
	} `json:"release-groups"`
}

// mbArtistLookupResponse is for single artist lookup with release-groups
type mbArtistLookupResponse struct {
	ID             string `json:"id"`
	Name           string `json:"name"`
	SortName       string `json:"sort-name"`
	Type           string `json:"type"`
	Country        string `json:"country"`
	Disambiguation string `json:"disambiguation"`
	LifeSpan       struct {
		Begin string `json:"begin"`
		End   string `json:"end"`
	} `json:"life-span"`
	ReleaseGroups []struct {
		ID               string `json:"id"`
		Title            string `json:"title"`
		PrimaryType      string `json:"primary-type"`
		FirstReleaseDate string `json:"first-release-date"`
	} `json:"release-groups"`
}

// mbReleaseLookupResponse is for single release lookup
type mbReleaseLookupResponse struct {
	ID           string `json:"id"`
	Title        string `json:"title"`
	Date         string `json:"date"`
	Country      string `json:"country"`
	ArtistCredit []struct {
		Artist struct {
			ID   string `json:"id"`
			Name string `json:"name"`
		} `json:"artist"`
	} `json:"artist-credit"`
	Media []struct {
		Position int `json:"position"`
		Tracks   []struct {
			ID        string `json:"id"`
			Position  int    `json:"position"`
			Title     string `json:"title"`
			Length    int    `json:"length"`
			Recording struct {
				ID string `json:"id"`
			} `json:"recording"`
		} `json:"tracks"`
	} `json:"media"`
}

// mbRecordingLookupResponse is for single recording lookup
type mbRecordingLookupResponse struct {
	ID           string `json:"id"`
	Title        string `json:"title"`
	Length       int    `json:"length"`
	ArtistCredit []struct {
		Artist struct {
			ID   string `json:"id"`
			Name string `json:"name"`
		} `json:"artist"`
	} `json:"artist-credit"`
	Releases []struct {
		ID    string `json:"id"`
		Title string `json:"title"`
	} `json:"releases"`
}

// Search methods with caching

func (c *Client) SearchTracks(ctx context.Context, query string, limit, offset int, skipCache bool) (*SearchResponse[TrackResult], error) {
	limit = normalizeLimit(limit)
	cacheKey := c.buildCacheKey("recording", query, limit, offset)

	if !skipCache {
		if cached, ok := c.cacheGet(ctx, cacheKey); ok {
			if radarReadBounded(ctx) && len(cached) > 1048576 {
				return nil, fmt.Errorf("radar cached response exceeds budget")
			}
			var resp SearchResponse[TrackResult]
			if err := json.Unmarshal([]byte(cached), &resp); err == nil {
				return &resp, nil
			}
		}
	}

	reqURL := fmt.Sprintf("%s/recording?query=%s&limit=%d&offset=%d&fmt=json",
		baseURL, url.QueryEscape(query), limit, offset)

	body, err := c.doRequest(ctx, reqURL)
	if err != nil {
		return nil, err
	}

	var mbResp mbRecordingResponse
	if err := json.Unmarshal(body, &mbResp); err != nil {
		return nil, fmt.Errorf("failed to parse MusicBrainz response: %w", err)
	}

	results := c.trackResults(mbResp)

	resp := &SearchResponse[TrackResult]{
		Results: results,
		Total:   mbResp.Count,
		Limit:   limit,
		Offset:  mbResp.Offset,
	}

	if respJSON, err := json.Marshal(resp); err == nil {
		c.cacheSet(ctx, cacheKey, string(respJSON), searchTTL)
	}

	return resp, nil
}

func (c *Client) trackResults(mbResp mbRecordingResponse) []TrackResult {
	results := make([]TrackResult, 0, len(mbResp.Recordings))
	for _, rec := range mbResp.Recordings {
		track := TrackResult{
			MBID:             rec.ID,
			FirstReleaseDate: rec.FirstReleaseDate,
			Title:            rec.Title,
			Score:            rec.Score,
			Duration:         rec.Length,
		}

		if len(rec.ArtistCredit) > 0 {
			track.Artist = rec.ArtistCredit[0].Artist.Name
			track.ArtistMBID = rec.ArtistCredit[0].Artist.ID
		}
		credits := rec.ArtistCredit
		if len(credits) > maxArtistCredits {
			credits = credits[:maxArtistCredits]
			track.ArtistCreditsTruncated = true
		}
		for _, credit := range credits {
			track.ArtistCredits = append(track.ArtistCredits, ArtistCredit{
				MBID: credit.Artist.ID,
				Name: credit.Artist.Name,
			})
		}

		if len(rec.Releases) > 0 {
			release := rec.Releases[0]
			track.Album = release.Title
			track.AlbumMBID = release.ReleaseGroup.ID
			track.ReleaseID = release.ID
			track.ReleaseGroupMBID = release.ReleaseGroup.ID
			track.CoverArtURL = c.GetCoverArtURL(release.ID)
			track.ReleaseDate = release.Date
			if len(release.Media) > 0 && len(release.Media[0].Tracks) > 0 {
				track.TrackNumber = release.Media[0].Tracks[0].Position
			}
		}

		results = append(results, track)
	}
	return results
}

func (c *Client) SearchArtists(ctx context.Context, query string, limit, offset int, skipCache bool) (*SearchResponse[ArtistResult], error) {
	limit = normalizeLimit(limit)
	cacheKey := c.buildCacheKey("artist", query, limit, offset)

	if !skipCache {
		if cached, ok := c.cacheGet(ctx, cacheKey); ok {
			var resp SearchResponse[ArtistResult]
			if err := json.Unmarshal([]byte(cached), &resp); err == nil {
				return &resp, nil
			}
		}
	}

	reqURL := fmt.Sprintf("%s/artist?query=%s&limit=%d&offset=%d&fmt=json",
		baseURL, url.QueryEscape(query), limit, offset)

	body, err := c.doRequest(ctx, reqURL)
	if err != nil {
		return nil, err
	}

	var mbResp mbArtistResponse
	if err := json.Unmarshal(body, &mbResp); err != nil {
		return nil, fmt.Errorf("failed to parse MusicBrainz response: %w", err)
	}

	results := make([]ArtistResult, 0, len(mbResp.Artists))
	for _, artist := range mbResp.Artists {
		results = append(results, ArtistResult{
			MBID:           artist.ID,
			Name:           artist.Name,
			SortName:       artist.SortName,
			Type:           artist.Type,
			Country:        artist.Country,
			Disambiguation: artist.Disambiguation,
			Score:          artist.Score,
		})
	}

	resp := &SearchResponse[ArtistResult]{
		Results: results,
		Total:   mbResp.Count,
		Limit:   limit,
		Offset:  mbResp.Offset,
	}

	if respJSON, err := json.Marshal(resp); err == nil {
		c.cacheSet(ctx, cacheKey, string(respJSON), searchTTL)
	}

	return resp, nil
}

func (c *Client) SearchAlbums(ctx context.Context, query string, limit, offset int, skipCache bool) (*SearchResponse[AlbumResult], error) {
	limit = normalizeLimit(limit)
	cacheKey := c.buildCacheKey("release-group", query, limit, offset)

	if !skipCache {
		if cached, ok := c.cacheGet(ctx, cacheKey); ok {
			var resp SearchResponse[AlbumResult]
			if err := json.Unmarshal([]byte(cached), &resp); err == nil {
				return &resp, nil
			}
		}
	}

	reqURL := fmt.Sprintf("%s/release-group?query=%s&limit=%d&offset=%d&fmt=json",
		baseURL, url.QueryEscape(query), limit, offset)

	body, err := c.doRequest(ctx, reqURL)
	if err != nil {
		return nil, err
	}

	var mbResp mbReleaseGroupResponse
	if err := json.Unmarshal(body, &mbResp); err != nil {
		return nil, fmt.Errorf("failed to parse MusicBrainz response: %w", err)
	}

	results := make([]AlbumResult, 0, len(mbResp.ReleaseGroups))
	for _, rg := range mbResp.ReleaseGroups {
		album := AlbumResult{
			MBID:           rg.ID,
			Title:          rg.Title,
			PrimaryType:    rg.PrimaryType,
			SecondaryTypes: rg.SecondaryTypes,
			ReleaseDate:    rg.FirstReleaseDate,
			Score:          rg.Score,
		}

		if len(rg.ArtistCredit) > 0 {
			album.Artist = rg.ArtistCredit[0].Artist.Name
			album.ArtistMBID = rg.ArtistCredit[0].Artist.ID
		}

		if len(rg.Releases) > 0 {
			album.TrackCount = rg.Releases[0].TrackCount
		}

		results = append(results, album)
	}

	resp := &SearchResponse[AlbumResult]{
		Results: results,
		Total:   mbResp.Count,
		Limit:   limit,
		Offset:  mbResp.Offset,
	}

	if respJSON, err := json.Marshal(resp); err == nil {
		c.cacheSet(ctx, cacheKey, string(respJSON), searchTTL)
	}

	return resp, nil
}

// Browse/lookup methods

// GetArtist fetches artist details with discography from MusicBrainz
func (c *Client) GetArtist(ctx context.Context, mbID string) (*Artist, error) {
	cacheKey := fmt.Sprintf("mb:artist-full:%s", mbID)

	if cached, ok := c.cacheGet(ctx, cacheKey); ok {
		var artist Artist
		if err := json.Unmarshal([]byte(cached), &artist); err == nil {
			// This cache contains release groups too. Repair legacy URL projection
			// without expiring metadata, rewriting the cache or fetching again.
			for i := range artist.Releases {
				artist.Releases[i].CoverArtURL = c.releaseGroupCoverArtURL(releaseGroupID(artist.Releases[i].ID))
			}
			return &artist, nil
		}
	}

	endpoint := fmt.Sprintf("%s/artist/%s?fmt=json&inc=release-groups", baseURL, url.PathEscape(mbID))

	body, err := c.doRequest(ctx, endpoint)
	if err != nil {
		return nil, err
	}

	var mbResp mbArtistLookupResponse
	if err := json.Unmarshal(body, &mbResp); err != nil {
		return nil, fmt.Errorf("failed to parse response: %w", err)
	}

	artist := &Artist{
		ID:             mbResp.ID,
		Name:           mbResp.Name,
		SortName:       mbResp.SortName,
		Type:           mbResp.Type,
		Country:        mbResp.Country,
		Disambiguation: mbResp.Disambiguation,
		BeginDate:      mbResp.LifeSpan.Begin,
		EndDate:        mbResp.LifeSpan.End,
		Releases:       make([]Release, 0, len(mbResp.ReleaseGroups)),
	}

	for _, rg := range mbResp.ReleaseGroups {
		release := Release{
			ID:          rg.ID,
			Title:       rg.Title,
			Date:        rg.FirstReleaseDate,
			CoverArtURL: c.releaseGroupCoverArtURL(releaseGroupID(rg.ID)),
		}
		artist.Releases = append(artist.Releases, release)
	}

	if artistJSON, err := json.Marshal(artist); err == nil {
		c.cacheSet(ctx, cacheKey, string(artistJSON), entityLookupTTL)
	}

	return artist, nil
}

// GetRelease fetches release/album details with track listing from MusicBrainz
func (c *Client) GetRelease(ctx context.Context, mbID string) (*Release, error) {
	cacheKey := fmt.Sprintf("mb:release:%s", mbID)

	if cached, ok := c.cacheGet(ctx, cacheKey); ok {
		var release Release
		if err := json.Unmarshal([]byte(cached), &release); err == nil {
			return &release, nil
		}
	}

	endpoint := fmt.Sprintf("%s/release/%s?fmt=json&inc=artist-credits+recordings", baseURL, url.PathEscape(mbID))

	body, err := c.doRequest(ctx, endpoint)
	if err != nil {
		return nil, err
	}

	var mbResp mbReleaseLookupResponse
	if err := json.Unmarshal(body, &mbResp); err != nil {
		return nil, fmt.Errorf("failed to parse response: %w", err)
	}

	release := &Release{
		ID:          mbResp.ID,
		Title:       mbResp.Title,
		Date:        mbResp.Date,
		Country:     mbResp.Country,
		CoverArtURL: c.GetCoverArtURL(mbResp.ID),
		Tracks:      make([]Track, 0),
	}

	if len(mbResp.ArtistCredit) > 0 {
		release.Artist = mbResp.ArtistCredit[0].Artist.Name
		release.ArtistID = mbResp.ArtistCredit[0].Artist.ID
	}

	for _, media := range mbResp.Media {
		for _, t := range media.Tracks {
			track := Track{
				ID:       t.Recording.ID,
				Title:    t.Title,
				Duration: t.Length,
				Position: t.Position,
				Artist:   release.Artist,
				ArtistID: release.ArtistID,
				Album:    release.Title,
				AlbumID:  release.ID,
			}
			release.Tracks = append(release.Tracks, track)
		}
	}

	release.TrackCount = len(release.Tracks)

	if releaseJSON, err := json.Marshal(release); err == nil {
		c.cacheSet(ctx, cacheKey, string(releaseJSON), entityLookupTTL)
	}

	return release, nil
}

// GetRecording fetches recording/track details from MusicBrainz
func (c *Client) GetRecording(ctx context.Context, mbID string) (*Track, error) {
	cacheKey := fmt.Sprintf("mb:recording:%s", mbID)

	if cached, ok := c.cacheGet(ctx, cacheKey); ok {
		var track Track
		if err := json.Unmarshal([]byte(cached), &track); err == nil {
			return &track, nil
		}
	}

	endpoint := fmt.Sprintf("%s/recording/%s?fmt=json&inc=artist-credits+releases", baseURL, url.PathEscape(mbID))

	body, err := c.doRequest(ctx, endpoint)
	if err != nil {
		return nil, err
	}

	var mbResp mbRecordingLookupResponse
	if err := json.Unmarshal(body, &mbResp); err != nil {
		return nil, fmt.Errorf("failed to parse response: %w", err)
	}

	track := &Track{
		ID:       mbResp.ID,
		Title:    mbResp.Title,
		Duration: mbResp.Length,
	}

	if len(mbResp.ArtistCredit) > 0 {
		track.Artist = mbResp.ArtistCredit[0].Artist.Name
		track.ArtistID = mbResp.ArtistCredit[0].Artist.ID
	}

	if len(mbResp.Releases) > 0 {
		track.Album = mbResp.Releases[0].Title
		track.AlbumID = mbResp.Releases[0].ID
	}

	if trackJSON, err := json.Marshal(track); err == nil {
		c.cacheSet(ctx, cacheKey, string(trackJSON), entityLookupTTL)
	}

	return track, nil
}

// GetCoverArtURL returns the Cover Art Archive URL for a release
func (c *Client) GetCoverArtURL(releaseID string) string {
	return fmt.Sprintf("%s/release/%s/front-250", coverArtURL, releaseID)
}

// releaseGroupID is deliberately distinct from an edition ID. GetArtist's
// discography contains groups, not concrete releases.
type releaseGroupID string

func (c *Client) releaseGroupCoverArtURL(groupID releaseGroupID) string {
	return fmt.Sprintf("%s/release-group/%s/front-250", coverArtURL, groupID)
}

// HTTP client helpers

func (c *Client) requestWithRetry(ctx context.Context, reqURL string) ([]byte, error) {
	log := logger.Default().WithComponent("musicbrainz")
	cfg := apperrors.MusicBrainzRetryConfig()
	interactive := interactiveCatalogRead(ctx)
	var maxBody int64
	if radarReadBounded(ctx) {
		cfg.MaxRetries = 1
		maxBody = 1048576
	}
	if recordingSourceRead(ctx) {
		// MusicBrainz sheds load with brief 503s. The caller's deadline still bounds both tries.
		cfg.MaxRetries = 1
		maxBody = recordingSourceMaxBytes
	}
	if interactive {
		cfg.MaxRetries = 0
		maxBody = 1 << 20
	}

	var result []byte
	err := apperrors.Retry(ctx, cfg, func(ctx context.Context) error {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, reqURL, nil)
		if err != nil {
			return fmt.Errorf("failed to create request: %w", err)
		}

		req.Header.Set("User-Agent", userAgent)
		req.Header.Set("Accept", "application/json")

		resp, err := c.doPacedRequest(req)
		if err != nil {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			if errors.Is(err, ErrCatalogBusy) {
				return ErrCatalogBusy
			}
			if !interactive {
				log.Warn(ctx, "MusicBrainz request failed, may retry", map[string]interface{}{
					"url":   reqURL,
					"error": err.Error(),
				})
			}
			return apperrors.MusicBrainzError(fmt.Sprintf("request failed: %v", err))
		}
		defer resp.Body.Close()

		if resp.StatusCode == http.StatusNotFound {
			return ErrNotFound
		}

		if interactive && (resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode == http.StatusServiceUnavailable) {
			return ErrCatalogBusy
		}

		// Check for rate limiting (429)
		if resp.StatusCode == http.StatusTooManyRequests {
			if !interactive {
				log.Warn(ctx, "MusicBrainz rate limited, will retry", map[string]interface{}{
					"url": reqURL,
				})
			}
			return apperrors.MusicBrainzError("rate limited")
		}

		// Check for retryable server errors
		if apperrors.HTTPRetryableStatus(resp.StatusCode) {
			if !interactive {
				log.Warn(ctx, "MusicBrainz server error, will retry", map[string]interface{}{
					"url":    reqURL,
					"status": resp.StatusCode,
				})
			}
			return apperrors.MusicBrainzError(fmt.Sprintf("server error: %d", resp.StatusCode))
		}

		if resp.StatusCode != http.StatusOK {
			if resp.StatusCode >= 400 && resp.StatusCode < 500 && resp.StatusCode != http.StatusRequestTimeout {
				return fmt.Errorf("%w: status %d", ErrSearchRejected, resp.StatusCode)
			}
			return fmt.Errorf("MusicBrainz API returned status %d", resp.StatusCode)
		}

		var reader io.Reader = resp.Body
		if maxBody > 0 {
			reader = io.LimitReader(resp.Body, maxBody+1)
		}
		body, err := io.ReadAll(reader)
		if err != nil {
			return fmt.Errorf("failed to read response body: %w", err)
		}
		if maxBody > 0 && int64(len(body)) > maxBody {
			return fmt.Errorf("MusicBrainz provider response exceeds budget")
		}

		result = body
		return nil
	})

	if err != nil {
		if !interactive {
			log.Error(ctx, "MusicBrainz request failed after retries", map[string]interface{}{
				"url": reqURL,
			}, err)
		}
		return nil, err
	}

	return result, nil
}

func (c *Client) buildCacheKey(entityType, query string, limit, offset int) string {
	hash := sha256.Sum256([]byte(fmt.Sprintf("%s:%d:%d", query, limit, offset)))
	// Only recording search gained first-release and multi-credit evidence.
	// Do not accept old DTOs as enriched results or flush unrelated metadata.
	if entityType == "recording" {
		entityType = "recording-v2"
	}
	return fmt.Sprintf("mb:%s:%s", entityType, hex.EncodeToString(hash[:8]))
}

func normalizeLimit(limit int) int {
	if limit <= 0 {
		return defaultLimit
	}
	if limit > maxLimit {
		return maxLimit
	}
	return limit
}
