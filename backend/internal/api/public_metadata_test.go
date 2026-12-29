package api

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/golang-jwt/jwt/v5"
	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/discovery"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
)

const (
	indexArtist = "ad000000-0000-4000-8000-000000000001"
	indexAlbum  = "ad000000-0000-4000-8000-000000000002"
	indexSong   = "ad000000-0000-4000-8000-000000000003"
)

func searchFixture(t *testing.T) *metadataindex.Index {
	t.Helper()
	f := catalogtest.Feed(0, 4,
		catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, MBID: indexArtist, Title: "Cold Start"}},
		catalog.Record{Identity: catalog.Identity{Kind: catalog.Album, MBID: indexAlbum, Title: "Distant Sky", Artist: "Cold Start", ArtistMBIDs: []string{indexArtist}, ReleaseDate: "2025-12-01"}},
		catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: indexSong, Title: "Frost", Artist: "Cold Start", ArtistMBIDs: []string{indexArtist}, Album: "Distant Sky", AlbumMBID: indexAlbum, DurationMS: 215000, ReleaseDate: "2025-12-01"}})
	path := filepath.Join(t.TempDir(), "metadata.sqlite")
	if _, err := metadataindex.Build(t.Context(), path, bytes.NewReader(f)); err != nil {
		t.Fatal(err)
	}
	idx, err := metadataindex.Open(t.Context(), path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { idx.Close() })
	return idx
}

func TestPublicMetadataOutageAndRecovery(t *testing.T) {
	idx := searchFixture(t)
	const outside = "ad000000-0000-4000-8000-000000000099"
	var calls, status atomic.Int32
	transport := discoveryCatalogTransport(func(r *http.Request) (*http.Response, error) {
		calls.Add(1)
		if r.URL.Host != "musicbrainz.org" || !strings.HasPrefix(r.URL.Path, "/ws/2/") {
			t.Errorf("unexpected provider %s", r.URL.Host)
		}
		code, body := int(status.Load()), ""
		switch code {
		case 200:
			body = `{"count":1,"offset":0,"artists":[{"id":"` + outside + `","name":"Live provider"}]}`
		case 201:
			code, body = 200, `{"count":0,"offset":0,"artists":[]}`
		case 202:
			code, body = 200, `{"count":2,"offset":0,"artists":null}`
		case 203:
			return nil, io.ErrUnexpectedEOF
		case 204:
			<-r.Context().Done()
			return nil, r.Context().Err()
		}
		return &http.Response{StatusCode: code, Body: io.NopCloser(strings.NewReader(body))}, nil
	})
	mb := musicbrainz.NewClientWithTransport(nil, transport)
	source := &discoveryCatalogSource{}
	sessions := make(previewSearchSessions, 4)
	cfg, token := mountPreview(t)
	cfg.MBHandlers = musicbrainz.NewHandlers(discovery.NewPublicSearch(mb, idx))
	cfg.DiscoveryHandlers = discovery.NewHandlersWithAssistAndSelectionStore(discovery.NewService(discovery.ServiceConfig{
		Providers: []discovery.Provider{source}, MusicCatalog: mb, MetadataIndex: idx,
	}), nil, sessions)
	handler := NewRouterWithConfig(&cfg)
	get := func(ctx context.Context, path string, provider, want int, match string, local bool) {
		t.Helper()
		status.Store(int32(provider))
		before := calls.Load()
		r := httptest.NewRequestWithContext(ctx, http.MethodGet, "/api/v1/"+path, nil)
		r.Header.Set("Authorization", "Bearer "+token)
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, r)
		body := w.Body.String()
		if w.Code != want || !strings.Contains(body, match) || strings.Contains(body, `"indexAsOf"`) != local || !json.Valid(w.Body.Bytes()) {
			t.Fatalf("%s provider %d -> HTTP %d: %.420s", path, provider, w.Code, body)
		}
		if local && (strings.Contains(body, "sourceUrl") || strings.Contains(body, `"canSave":true`) || strings.Contains(body, `"playable":true`) || strings.Contains(body, outside)) {
			t.Fatal("a public result cannot confer source or account rights")
		}
		expected := int32(1)
		if strings.HasPrefix(path, "discovery/search?") {
			expected = 3
		}
		if want == 400 {
			expected = 0
		}
		if got := calls.Load() - before; got != expected || source.calls.Load() != 0 || len(sessions) != 0 {
			t.Fatalf("%s: upstream %d (want %d), sources %d, sessions %d", path, got, expected, source.calls.Load(), len(sessions))
		}
	}
	ctx := t.Context()
	artist := "discovery/catalog?q=Cold+Start&kind=artist"
	get(ctx, artist+"&offset=500", 503, 400, "INVALID_OFFSET", false)
	get(ctx, artist, 200, 200, outside, false)
	get(ctx, artist, 201, 200, `"results":[]`, false)
	get(ctx, artist, 503, 200, indexArtist, true)
	get(ctx, "discovery/catalog?q=Cold+Start+Distant+Sky&kind=album", 429, 200, indexAlbum, true)
	get(ctx, artist, 502, 200, indexArtist, true)
	get(ctx, artist, 202, 200, indexArtist, true)
	get(ctx, artist, 203, 200, indexArtist, true)
	get(ctx, artist, 400, 503, "CATALOG_UNAVAILABLE", false)
	get(ctx, artist, 404, 503, "CATALOG_UNAVAILABLE", false)
	get(ctx, artist+"&offset=8", 503, 503, "CATALOG_UNAVAILABLE", false)
	get(ctx, "discovery/catalog?q=Absent&kind=artist", 503, 503, `"busy":true`, false)
	get(ctx, artist, 200, 200, outside, false)
	get(ctx, "musicbrainz/search/artists?q=Cold+Start", 503, 200, indexArtist, true)
	get(ctx, "musicbrainz/search/albums?q=Cold+Start", 503, 200, indexAlbum, true)
	get(ctx, "musicbrainz/search/tracks?q=Cold+Start", 503, 200, indexSong, true)
	get(ctx, "discovery/search?q=Cold+Start&providers=musicbrainz", 503, 200, indexSong, true)
	start := time.Now()
	get(ctx, artist, 204, 200, indexArtist, true)
	if time.Since(start) >= 4*time.Second {
		t.Fatal("provider exhausted the fallback budget")
	}
	if err := idx.Close(); err != nil {
		t.Fatal(err)
	}
	get(ctx, artist, 503, 503, `"busy":true`, false)
	get(ctx, artist, 200, 200, outside, false)
	t.Logf("%d paced public metadata calls, no source reads or sessions", calls.Load())
}

func TestPublicArtistTitleOutagePreservesCreditAndEntityKind(t *testing.T) {
	idx := searchFixture(t)
	var calls atomic.Int32
	transport := discoveryCatalogTransport(func(r *http.Request) (*http.Response, error) {
		calls.Add(1)
		if !strings.Contains(r.URL.Query().Get("query"), " AND arid:") {
			t.Error("missing artist constraint")
		}
		return &http.Response{StatusCode: http.StatusServiceUnavailable, Body: http.NoBody}, nil
	})
	cfg, token := mountPreview(t)
	cfg.MBClient = musicbrainz.NewClientWithTransport(nil, transport)
	cfg.MetadataIndex = idx
	router := NewRouterWithConfig(&cfg)
	get := func(artist, query string, want int, identity string) {
		t.Helper()
		req := httptest.NewRequestWithContext(t.Context(), "GET", "/api/v1/artists/"+artist+"/search?limit=20&"+query, nil)
		req.Header.Set("Authorization", "Bearer "+token)
		w := httptest.NewRecorder()
		router.ServeHTTP(w, req)
		if w.Code != want {
			t.Fatalf("%s: %d %s", query, w.Code, w.Body)
		}
		if want != 200 {
			return
		}
		var page struct {
			Results []struct {
				RecordingMBID, ReleaseGroupMBID string
				ArtistCredits                   []musicbrainz.ArtistCredit
			}
			IndexAsOf            *time.Time
			Total, Limit, Offset int
			HasMore, Truncated   bool
		}
		if err := json.Unmarshal(w.Body.Bytes(), &page); err != nil || page.IndexAsOf == nil || page.Limit != 20 || page.Offset != 0 || page.Total != 1 || page.HasMore || page.Truncated || len(page.Results) != 1 {
			t.Fatalf("bad scoped page: %v, %s", err, w.Body)
		}
		r := page.Results[0]
		if r.RecordingMBID+r.ReleaseGroupMBID != identity || len(r.ArtistCredits) != 1 || r.ArtistCredits[0].MBID != artist || r.ArtistCredits[0].Name != "Cold Start" {
			t.Fatalf("wrong identity: %+v", r)
		}
	}
	get(indexArtist, "kind=song&q=Frost", 200, indexSong)
	get(indexArtist, "kind=album&q=Distant+Sky", 200, indexAlbum)
	get("ad000000-0000-4000-8000-000000000099", "kind=song&q=Frost", 503, "")
	get(indexArtist, "kind=album&q=Distant+Sky&offset=20", 503, "")
	get(indexArtist, "kind=song&q=Frost&offset=500", 400, "")
	if calls.Load() != 4 {
		t.Fatalf("dispatched %d times", calls.Load())
	}
}

func TestPublicIndexReleaseRadarUsesLocalMembershipAfterProviderFailure(t *testing.T) {
	database, ctx := newPlaylistMixTestDB(t)
	user := seedMixUser(t, database, "metadata-fallback@example.test")
	var seed, song int64
	for _, row := range []struct {
		mbid string
		id   *int64
	}{{uuid.NewString(), &seed}, {indexSong, &song}} {
		if err := database.QueryRowContext(ctx, `INSERT INTO tracks(identity_hash,title,artist,mb_artist_id,mb_recording_id,mb_verified)
VALUES($1,'Synthetic title','Synthetic artist',$2,$3,true) RETURNING id`, uuid.NewString(), indexArtist, row.mbid).Scan(row.id); err != nil {
			t.Fatal(err)
		}
	}
	add := func(id int64) {
		t.Helper()
		if _, err := database.ExecContext(ctx, `INSERT INTO user_library(user_id,track_id) VALUES($1,$2)`, user, id); err != nil {
			t.Fatal(err)
		}
	}
	add(seed)
	now := time.Date(2026, 1, 2, 0, 0, 0, 0, time.UTC)
	if _, err := database.ExecContext(ctx, `INSERT INTO play_events(user_id,track_id,played_at) VALUES($1,$2,$3)`, user, seed, now.Add(-time.Hour)); err != nil {
		t.Fatal(err)
	}
	idx := searchFixture(t)
	var requests atomic.Int32
	provider := discoveryCatalogTransport(func(r *http.Request) (*http.Response, error) {
		requests.Add(1)
		if r.URL.Path != "/ws/2/recording" || r.URL.Query().Get("query") != "(arid:"+indexArtist+") AND firstreleasedate:[2025-10-04 TO 2026-01-02]" {
			t.Error("unexpected provider path or scope")
		}
		return &http.Response{StatusCode: http.StatusServiceUnavailable, Body: http.NoBody}, nil
	})
	key := uuid.NewString()
	authService := auth.NewService(nil, nil, key)
	token, err := jwt.NewWithClaims(jwt.SigningMethodHS256, auth.Claims{UserID: user.String(), RegisteredClaims: jwt.RegisteredClaims{ExpiresAt: jwt.NewNumericDate(time.Now().Add(time.Minute))}}).SignedString([]byte(key))
	if err != nil {
		t.Fatal(err)
	}
	read := func(want int, policy string) []byte {
		t.Helper()
		library := db.NewLibraryRepository(database)
		service := discovery.NewDailyRadarService(db.NewPlayEventRepository(database), library, musicbrainz.NewClientWithTransport(nil, provider), database).WithMetadataIndex(idx)
		h := NewReleaseRadarHandlers(service, library, true)
		h.now = func() time.Time { return now }
		router := NewRouterWithConfig(&RouterConfig{AuthHandlers: auth.NewHandlers(authService), AuthService: authService, ReleaseRadarHandlers: h})
		r := httptest.NewRequestWithContext(t.Context(), "GET", "/api/v1/me/discovery/releases", nil)
		r.Header.Set("Authorization", "Bearer "+token)
		if policy != "" {
			r.Header.Set("X-SoundQ-Radar-Policy", policy)
		}
		w := httptest.NewRecorder()
		router.ServeHTTP(w, r)
		if w.Code != want || w.Header().Get("Cache-Control") != "private, no-store" {
			t.Fatalf("unexpected status %d: %s", w.Code, w.Body)
		}
		return w.Body.Bytes()
	}
	first := read(200, discovery.RadarVarietyPolicy)
	var p discovery.RadarPage
	if err := json.Unmarshal(first, &p); err != nil || p.IndexAsOf == nil || p.Coverage.ProviderStatus != "unavailable" || len(p.Items) != 1 || p.Items[0].RecordingMbid != indexSong ||
		p.Items[0].ReleaseMbid != "" || p.Items[0].ReleaseGroupMbid != "" || bytes.Contains(first, []byte(`"stale"`)) {
		t.Fatalf("recovered a different result: %s", first)
	}
	read(503, "")
	add(song)
	read(503, discovery.RadarVarietyPolicy)
	if _, err := database.ExecContext(ctx, `DELETE FROM user_library WHERE user_id=$1 AND track_id=$2`, user, song); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(read(200, discovery.RadarVarietyPolicy), first) || requests.Load() != 1 {
		t.Fatal("router restart or fresh membership read changed the daily admission")
	}
}

func TestPublicMetadataRejectsCanceledCallsAndIncompleteCredits(t *testing.T) {
	index := searchFixture(t)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	var calls atomic.Int32
	transport := discoveryCatalogTransport(func(*http.Request) (*http.Response, error) {
		if calls.Add(1) == 1 {
			cancel()
		}
		return &http.Response{StatusCode: http.StatusServiceUnavailable, Body: http.NoBody}, nil
	})
	search := discovery.NewPublicSearch(musicbrainz.NewClientWithTransport(nil, transport), index)
	for i := 0; i < 2; i++ {
		if reply, err := search.SearchTracks(ctx, "Frost", 8, 0, false); !errors.Is(err, context.Canceled) || reply != nil {
			t.Fatalf("canceled read recovered: %+v %v", reply, err)
		}
	}
	if calls.Load() != 1 {
		t.Fatal("a canceled request reached the provider")
	}
	reply, err := search.SearchTracks(t.Context(), "Frost", 8, 0, false)
	if err != nil || reply.IndexAsOf == nil || len(reply.Results) != 1 {
		t.Fatalf("no local track after cancellation: %+v %v", reply, err)
	}
	row := reply.Results[0]
	if row.Artist != "Cold Start" || row.ArtistMBID != indexArtist || len(row.ArtistCredits) != 0 || !row.ArtistCreditsTruncated || row.ReleaseID != "" {
		t.Fatalf("incomplete credits or invented edition: %+v", row)
	}
}
