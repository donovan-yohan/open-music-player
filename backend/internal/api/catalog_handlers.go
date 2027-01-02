package api

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"mime"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/discovery"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/slskd"
)

const catalogStreamPattern = "GET /api/v1/catalog/recordings/{mb_id}/stream"

type CatalogOptions struct {
	Repository             *db.CatalogRepository
	Pool                   *db.RadioPool
	MetadataIndex          *metadataindex.Index
	PeerAccounts           map[uuid.UUID]bool
	PeerSearch             func(context.Context, catalog.Record) ([]slskd.Listing, bool, error)
	TasteOnline            *discovery.TasteService
	Objects                catalog.AudioStore
	AnalyzeKeptSong        func(int64, catalog.Audio)
	Lookup                 func(context.Context, catalog.Record) ([]catalog.Source, bool)
	LiveMusic              func(ctx context.Context, kind, text, artist string) ([]catalog.Record, error)
	Releases               ReleaseReader
	Offers                 func(context.Context, string, string) ([]ReleaseOffer, bool, error)
	Location               *time.Location
	SimilarArtistAlgorithm string
}

type ReleaseOffer struct {
	Title     string `json:"title"`
	Indexer   string `json:"indexer"`
	SizeBytes int64  `json:"sizeBytes"`
}

type CatalogHandlers struct {
	CatalogOptions
	transfers          chan struct{}
	tasteWrites        chan struct{}
	presented          presentedSources
	selectionNamespace uuid.UUID
	liveBudget         time.Duration // liveMusicBudget, or less in a test that waits it out
}

func NewCatalogHandlers(o CatalogOptions) *CatalogHandlers {
	if o.Location == nil {
		o.Location = time.UTC
	}
	// Four bounded objects is at most 40 MB of admitted audio payload per server.
	return &CatalogHandlers{CatalogOptions: o, transfers: make(chan struct{}, 4), tasteWrites: make(chan struct{}, 4), selectionNamespace: uuid.New(), liveBudget: liveMusicBudget}
}

type catalogAction func(http.ResponseWriter, *http.Request, uuid.UUID) (any, error)

func advertiseSource(w http.ResponseWriter, name string) {
	const header = "X-SoundQ-Sources"
	if prior := w.Header().Get(header); prior != "" {
		name = prior + ", " + name
	} else if w.Header().Get("Access-Control-Allow-Origin") != "" {
		w.Header().Add("Access-Control-Expose-Headers", header)
	}
	w.Header().Set(header, name)
}

func (r *Router) registerCatalog() {
	h := r.catalog
	register := func(pattern string, budget time.Duration, action catalogAction) {
		fail := catalogError
		if pattern == discoverMusicPattern || pattern == discoverReleasePattern {
			fail = musicError
		}
		authorized := r.withAuth(func(w http.ResponseWriter, req *http.Request) {
			user := auth.GetUserFromContext(req.Context())
			if user == nil || user.UserID == uuid.Nil {
				writeLibraryError(w, 401, "UNAUTHORIZED", "authentication required")
				return
			}
			// Advertise the independent index even before the music catalog is published.
			// Unconfigured and older servers need no extra probe or search request.
			discoveryPage := pattern == "GET /api/v1/catalog/search" || pattern == "GET /api/v1/catalog/releases"
			if r.podcastsEnabled && discoveryPage {
				advertiseSource(w, "rss")
			}
			if h == nil || h.Repository == nil {
				fail(w, catalog.ErrUnavailable)
				return
			}
			if req.Method == http.MethodHead || req.URL.RawPath != "" || req.URL.ForceQuery || len(req.URL.RawQuery) > 4096 || (strings.Contains(pattern, "{mb_id}") && !catalog.ValidID(req.PathValue("mb_id"))) {
				fail(w, catalog.ErrInvalid)
				return
			}
			result, err := action(w, req, user.UserID)
			if err != nil {
				if discoveryPage && errors.Is(err, catalog.ErrUnpublished) && h.MetadataIndex != nil {
					advertiseSource(w, "recordings")
				}
				fail(w, err)
				return
			}
			if result != nil {
				writeLibraryJSON(w, http.StatusOK, result)
			}
		})
		r.mux.HandleFunc(pattern, func(w http.ResponseWriter, req *http.Request) {
			w.Header().Set("Cache-Control", "private, no-store")
			ctx, cancel := context.WithTimeout(req.Context(), budget)
			defer cancel()
			if req.Method == http.MethodPost {
				_ = http.NewResponseController(w).SetReadDeadline(time.Now().Add(3 * time.Second))
			}
			authorized(w, req.WithContext(ctx))
		})
	}
	legacy := tasteEndpoint{CatalogHandlers: h}
	imports := tasteEndpoint{CatalogHandlers: h, multiSource: true}
	register("GET /api/v1/me/discovery/taste", 4*time.Second, legacy.tasteSummary)
	register("POST /api/v1/me/discovery/taste", 7*time.Second, legacy.replaceTaste)
	register("POST /api/v1/me/discovery/taste/match", 15*time.Second, legacy.matchTaste)
	register("GET /api/v1/me/discovery/taste/imports", 4*time.Second, imports.tasteSummary)
	register("POST /api/v1/me/discovery/taste/imports", 7*time.Second, imports.replaceTaste)
	register("POST /api/v1/me/discovery/taste/imports/match", 15*time.Second, imports.matchTaste)
	register("GET /api/v1/me/discovery/picks", 15*time.Second, h.tastePicks)
	register("GET /api/v1/me/discovery/starters", radioRequestTimeout, r.libraryStarters)
	register(discoverMusicPattern, musicBudget, h.discoverMusic)
	register(discoverReleasePattern, discoverReleaseBudget, h.discoverRelease)
	register("GET /api/v1/catalog/search", 3*time.Second, h.search)
	register("GET /api/v1/catalog/source-search", 3*time.Second, h.sourceSearch)
	register("GET /api/v1/catalog/releases", 3*time.Second, h.releases)
	register("GET /api/v1/catalog/recordings/{mb_id}/sources", 12*time.Second, h.sources)
	register("POST /api/v1/catalog/recordings/{mb_id}/soulseek", 12*time.Second, h.soulseek)
	register("GET /api/v1/catalog/release-groups/{mb_id}/offers", 12*time.Second, h.offers)
	register("POST /api/v1/catalog/recordings/{mb_id}/reject", 5*time.Second, h.reject)
	register("POST /api/v1/catalog/recordings/{mb_id}/restore", 5*time.Second, h.restore)
	// A cold offer may spend the full preparation window waiting for a
	// worker. Leave room to verify and deliver the object or commit a Keep.
	const preparedBudget = db.RadioPreparationWait + 20*time.Second
	register("POST /api/v1/catalog/recordings/{mb_id}/save", preparedBudget, h.save)
	register(catalogStreamPattern, preparedBudget, h.stream)
	register("POST /api/v1/catalog/recommendations", 5*time.Second, h.recommend)
}

func catalogError(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, catalog.ErrInvalid):
		writeLibraryError(w, 400, "INVALID_REQUEST", "invalid catalog request")
	case errors.Is(err, catalog.ErrUnpublished):
		// Clients may fall back to provider search only when the index is
		// absent. A deadline or storage outage must not disclose the query.
		writeLibraryError(w, 404, "CATALOG_NOT_PUBLISHED", "catalog not published")
	case errors.Is(err, catalog.ErrNotFound):
		writeLibraryError(w, 404, "NOT_FOUND", "catalog item unavailable")
	case errors.Is(err, catalog.ErrChanged):
		writeLibraryError(w, 409, "SELECTION_CHANGED", "catalog selection changed")
	default:
		writeLibraryError(w, 503, "CATALOG_UNAVAILABLE", "catalog unavailable")
	}
}

func catalogQuery(req *http.Request, keys ...string) (url.Values, error) {
	q, err := url.ParseQuery(req.URL.RawQuery)
	if err != nil {
		return nil, catalog.ErrInvalid
	}
	for k, v := range q {
		if !slices.Contains(keys, k) || len(v) != 1 || v[0] == "" {
			return nil, catalog.ErrInvalid
		}
	}
	return q, nil
}

func (h *CatalogHandlers) search(_ http.ResponseWriter, r *http.Request, user uuid.UUID) (any, error) {
	return h.page(r, user, false)
}
func (h *CatalogHandlers) releases(_ http.ResponseWriter, r *http.Request, user uuid.UUID) (any, error) {
	return h.page(r, user, true)
}
func (h *CatalogHandlers) page(r *http.Request, user uuid.UUID, releases bool) (any, error) {
	s, err := pageQuery(r, releases)
	if err != nil {
		return nil, err
	}
	page, err := h.Repository.Search(r.Context(), user, s, time.Now().In(h.Location))
	page.OffersEnabled = h.Offers != nil
	return page, err
}

func pageQuery(r *http.Request, releases bool) (catalog.Search, error) {
	keys := []string{"offset", "limit"}
	if !releases {
		keys = append(keys, "q", "kind", "artistMbid", "albumMbid")
	}
	q, err := catalogQuery(r, keys...)
	if err != nil {
		return catalog.Search{}, err
	}
	return pageSearch(q, releases)
}

func pageSearch(q url.Values, releases bool) (catalog.Search, error) {
	s := catalog.Search{Kind: q.Get("kind"), Text: strings.TrimSpace(q.Get("q")), ArtistMBID: q.Get("artistMbid"), AlbumMBID: q.Get("albumMbid"), Releases: releases, Limit: 20}
	for k, v := range map[string]*int{"limit": &s.Limit, "offset": &s.Offset} {
		if q.Has(k) {
			n, err := strconv.Atoi(q.Get(k))
			if err != nil || strconv.Itoa(n) != q.Get(k) {
				return catalog.Search{}, catalog.ErrInvalid
			}
			*v = n
		}
	}
	return s, nil
}

// An ambiguous numeric target must never turn "Save and add" into just Save.
func catalogBody(w http.ResponseWriter, r *http.Request, fields map[string]any) (map[string]bool, error) {
	return boundedCatalogBody(w, r, 8192, fields)
}

func boundedCatalogBody(w http.ResponseWriter, r *http.Request, limit int64, fields map[string]any) (map[string]bool, error) {
	media, _, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if media != "application/json" || err != nil || r.URL.RawQuery != "" || r.ContentLength > limit {
		return nil, catalog.ErrInvalid
	}
	data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, limit))
	if err != nil || !utf8.Valid(data) {
		return nil, catalog.ErrInvalid
	}
	return catalogFields(data, fields)
}

func catalogFields(data []byte, fields map[string]any) (map[string]bool, error) {
	d := json.NewDecoder(bytes.NewReader(data))
	t, err := d.Token()
	if err != nil || t != json.Delim('{') {
		return nil, catalog.ErrInvalid
	}
	seen := map[string]bool{}
	for d.More() {
		token, err := d.Token()
		key, ok := token.(string)
		if err != nil || !ok || fields[key] == nil || seen[key] {
			return nil, catalog.ErrInvalid
		}
		var raw json.RawMessage
		if d.Decode(&raw) != nil || bytes.Equal(raw, []byte("null")) || json.Unmarshal(raw, fields[key]) != nil {
			return nil, catalog.ErrInvalid
		}
		seen[key] = true
	}
	if end, err := d.Token(); err != nil || end != json.Delim('}') || d.Decode(new(any)) != io.EOF {
		return nil, catalog.ErrInvalid
	}
	return seen, nil
}

func (h *CatalogHandlers) recommend(w http.ResponseWriter, r *http.Request, user uuid.UUID) (any, error) {
	in := catalog.Recommendation{Limit: 8}
	seen, err := catalogBody(w, r, map[string]any{"mode": &in.Mode, "playlistId": &in.PlaylistID, "seedTrackIds": &in.SeedTrackIDs, "seedMbid": &in.SeedMBID, "excludeMbids": &in.ExcludeMBIDs, "limit": &in.Limit})
	if err != nil || seen["playlistId"] != (in.Mode == "playlist") || (seen["seedTrackIds"] && len(in.SeedTrackIDs) == 0) || (seen["seedMbid"] && in.SeedMBID == "") {
		return nil, catalog.ErrInvalid
	}
	return h.Repository.Recommend(r.Context(), user, in, h.SimilarArtistAlgorithm)
}
