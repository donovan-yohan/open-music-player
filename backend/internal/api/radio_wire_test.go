package api

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/radio"
)

const radioFixtureSecret = "radio-fixture-only-not-a-real-secret"

func TestRadioWireRejectsInvalidInputBeforeRepository(t *testing.T) {
	// Deliberately unwired reader: malformed input must not enter storage or SQL.
	s := newRadioWireServer(t, NewRadioHandlers(nil, nil), nil)
	token := signNearbyTestToken(t, uuid.New(), radioFixtureSecret)
	if status, _, _ := radioWirePost(t, s, radioRecommendationsPath, "", `{"seedTrackIds":[7]}`); status != http.StatusUnauthorized {
		t.Fatalf("anonymous status=%d, want 401", status)
	}
	bounds := func(name string, count int) string { return `"` + name + `":[` + strings.Repeat("1,", count-1) + `1]` }
	cases := map[string]string{
		"non-object": `null`, "no seeds": `{}`, "empty seeds": `{"seedTrackIds":[]}`,
		"null seeds": `{"seedTrackIds":null}`, "null exclusion": `{"seedTrackIds":[1],"excludeTrackIds":null}`,
		"null ID": `{"seedTrackIds":[null]}`, "negative": `{"seedTrackIds":[-1]}`, "zero": `{"seedTrackIds":[1],"excludeTrackIds":[0]}`,
		"float": `{"seedTrackIds":[1.5]}`, "overflow": `{"seedTrackIds":[9223372036854775808]}`,
		"duplicate seed": `{"seedTrackIds":[1],"seedTrackIds":[2]}`, "duplicate exclude": `{"seedTrackIds":[1],"excludeTrackIds":[2],"excludeTrackIds":[]}`,
		"duplicate limit": `{"seedTrackIds":[1],"limit":0,"limit":1}`, "aliased field": `{"seedTrackIDs":[1]}`,
		"unknown option": `{"seedTrackIds":[1],"artificialFallback":true}`, "trailing value": `{"seedTrackIds":[1]} {}`,
		"overlong seed array with repeated IDs":      `{` + bounds("seedTrackIds", radio.MaxSeeds+1) + `}`,
		"overlong exclusion array with repeated IDs": `{"seedTrackIds":[1],` + bounds("excludeTrackIds", radio.MaxExclusions+1) + `}`,
		"high limit": `{"seedTrackIds":[1],"limit":11}`, "zero limit": `{"seedTrackIds":[1],"limit":0}`, "null limit": `{"seedTrackIds":[1],"limit":null}`,
		"overlong body":           `{"seedTrackIds":[1]}` + strings.Repeat(" ", radioMaxRequestBytes),
		"unknown mode":            `{"seedTrackIds":[1],"mode":"Mix"}`,
		"empty mode":              `{"seedTrackIds":[1],"mode":""}`,
		"null mode":               `{"seedTrackIds":[1],"mode":null}`,
		"numeric mode":            `{"seedTrackIds":[1],"mode":1}`,
		"duplicate mode":          `{"seedTrackIds":[1],"mode":"mix","mode":"playlist"}`,
		"v1 tempo":                `{"seedTrackIds":[1],"mixBpm":120}`,
		"playlist tempo":          `{"seedTrackIds":[1],"mode":"playlist","mixBpm":120}`,
		"null tempo":              `{"seedTrackIds":[1],"mode":"mix","mixBpm":null}`,
		"string tempo":            `{"seedTrackIds":[1],"mode":"mix","mixBpm":"120"}`,
		"low tempo":               `{"seedTrackIds":[1],"mode":"mix","mixBpm":29.99}`,
		"high tempo":              `{"seedTrackIds":[1],"mode":"mix","mixBpm":300.01}`,
		"context without mode":    `{"context":"library","sources":"all"}`,
		"context without sources": `{"context":"library","mode":"playlist"}`,
		"legacy context fields":   `{"seedTrackIds":[7],"variation":3}`,
		"ambiguous context":       `{"context":"playlist","playlistId":1,"mode":"playlist","sources":"all","seedTrackIds":[]}`,
		"missing playlist id":     `{"context":"playlist","mode":"playlist","sources":"all"}`,
		"invalid sources":         `{"context":"library","mode":"playlist","sources":"imports"}`,
		"no seed for song":        `{"context":"song","mode":"playlist","sources":"all"}`,
		"two types of seed":       `{"context":"song","mode":"mix","sources":"all","seedMbid":"e4df6ed1-5a78-4043-a9fa-e049cef6ba5a","seedTrackIds":[1]}`,
		"wrong case":              `{"context":"Library","mode":"playlist","sources":"all"}`,
		"legacy offset":           `{"seedTrackIds":[7],"offset":0}`,
		"v2 offset":               `{"mode":"playlist","seedTrackIds":[7],"offset":1}`,
		"null offset":             `{"context":"library","mode":"playlist","sources":"all","offset":null}`,
		"negative offset":         `{"context":"library","mode":"playlist","sources":"all","offset":-1}`,
		"large offset":            `{"context":"library","mode":"playlist","sources":"all","offset":513}`,
		"noninteger offset":       `{"context":"library","mode":"playlist","sources":"all","offset":0.5}`,
		"duplicate offset":        `{"context":"library","mode":"playlist","sources":"all","offset":0,"offset":1}`,
		"null variation":          `{"context":"library","mode":"playlist","sources":"all","variation":null}`,
		"negative variation":      `{"context":"library","mode":"playlist","sources":"all","variation":-1}`,
		"null mbids":              `{"context":"library","mode":"playlist","sources":"all","excludeMbids":null}`,
		"bad mbid":                `{"context":"library","mode":"playlist","sources":"all","excludeMbids":["not-a-recording"]}`,
		"too many mbids":          `{"context":"library","mode":"playlist","sources":"all","excludeMbids":[` + strings.Repeat(`"e4df6ed1-5a78-4043-a9fa-e049cef6ba5a",`, 32) + `"e4df6ed1-5a78-4043-a9fa-e049cef6ba5a"]}`,
		"repeated tempo":          `{"seedTrackIds":[1],"mode":"mix","mixBpm":120,"mixBpm":130}`,
	}
	for name, body := range cases {
		t.Run(name, func(t *testing.T) {
			status, headers, out := radioWirePost(t, s, radioRecommendationsPath, token, body)
			if status != http.StatusBadRequest || !strings.Contains(out, `"code":"INVALID_REQUEST"`) || headers.Get("Cache-Control") != "private, no-store" {
				t.Fatalf("status=%d cache=%q body=%s", status, headers.Get("Cache-Control"), out)
			}
		})
	}
}

func TestRadioLiveMixTempo(t *testing.T) {
	seeds := []radio.Seed{{Features: radio.Features{BPM: 120}}}
	pool := []radio.Candidate{
		{ID: 2, Features: radio.Features{BPM: 120}},
		{ID: 3, Features: radio.Features{BPM: 132.5}},
	}
	for _, tc := range []struct {
		body string
		want int64
	}{
		{`{"mixBpm":132.5,"mode":"mix","seedTrackIds":[1,4]}`, 3},
		{`{"mode":"mix","seedTrackIds":[1,4]}`, 2},
	} {
		r, err := decodeRadioRequest(strings.NewReader(tc.body))
		if err != nil {
			t.Fatal(err)
		}
		if matches := r.Matches(seeds, pool); len(matches) != 1 || matches[0].Candidate.ID != tc.want || seeds[0].Features.BPM != 120 {
			t.Fatalf("wrong tempo or mutated source: %+v %+v", matches, seeds)
		}
		if matches := r.Matches([]radio.Seed{{Position: 1, Features: seeds[0].Features}}, pool); len(matches) != 0 {
			t.Fatal("live tempo bypassed missing first seed")
		}
	}
}

func TestRadioWireModeSelection(t *testing.T) {
	s := newRadioWireServer(t, NewRadioHandlers(&radioIntakeReader{}, nil), nil)
	token := signNearbyTestToken(t, uuid.New(), radioFixtureSecret)
	for _, mode := range []string{"playlist", "mix"} {
		body := fmt.Sprintf(`{"seedTrackIds":[7],"mode":%q}`, mode)
		status, _, raw := radioWirePost(t, s, radioRecommendationsPath, token, body)
		var out radioResponse
		if status != 200 || json.Unmarshal([]byte(raw), &out) != nil || out.AlgorithmVersion != "owned-radio-"+mode+"-v2" || out.Recommendations == nil || len(out.Recommendations) != 0 {
			t.Errorf("%s empty response: status=%d body=%s", mode, status, raw)
		}
	}
}

func TestRadioWireOwnedPlayableReadOnlyPostgres(t *testing.T) {
	database, _ := newPlaylistMixTestDB(t)
	ctx, cancel := context.WithTimeout(t.Context(), 25*time.Second)
	defer cancel()
	if err := database.CheckDatabaseNotProtected(ctx); err != nil {
		t.Fatal(err)
	}
	owner := seedMixUser(t, database, "wire-owner@example.invalid")
	other := seedMixUser(t, database, "wire-other@example.invalid")
	seed := newRadioSeed(t, database, ctx)
	anchor := seed(owner, "Final track", "Artist", "radio/final", 180000, 120)
	previous := seed(owner, "Earlier track", "Previous Artist", "radio/earlier", 180000, 95)
	close := seed(owner, "Ranked close", "Other Artist", "radio/close", 180001, 122)
	fallback := seed(owner, "Artist fallback", "Artist", "radio/fallback", 180002, 0)
	olderMatch := seed(owner, "Earlier context fallback", "Previous Artist", "radio/older-match", 180003, 0)
	unrelated := seed(owner, "No evidence", "Unrelated", "radio/unrelated", 180004, 0)
	queued := seed(owner, "Already queued", "Artist", "radio/queued", 180005, 120)
	seed(owner, "Missing object", "Artist", "radio/missing", 180006, 120)
	seed(owner, "Zero bytes", "Artist", "radio/empty", 180007, 120)
	seed(owner, "Missing descriptor", "Artist", nil, 180008, 120)
	seed(owner, "Unknown duration", "Artist", "radio/no-duration", nil, 120)
	foreign := seed(other, "Foreign best", "Artist", "radio/foreign", 180009, 120)
	otherPositives := make([]int64, 0, radio.MaxLimit+2)
	for i := range radio.MaxLimit + 2 {
		otherPositives = append(otherPositives, seed(other, fmt.Sprintf("Foreign positive %d", i), "Artist", fmt.Sprintf("radio/foreign-match-%d", i), 180010, 120))
	}
	if _, err := database.ExecContext(ctx, `INSERT INTO track_metadata_overrides(user_id,track_id,title,artist) VALUES ($1,$2,'Corrected fallback','Displayed alias'),($1,$3,NULL,'Artist')`, owner, fallback, unrelated); err != nil {
		t.Fatal(err)
	}

	// Force ordinary requests onto a read-only connection; compare all durable
	// public table contents (including membership) around the wire journey.
	database.SetMaxOpenConns(1)
	database.SetMaxIdleConns(1)
	if _, err := database.ExecContext(ctx, `SET default_transaction_read_only=on`); err != nil {
		t.Fatal(err)
	}
	before := membershipSnapshot(t, database)
	beforeLibrary := radioLibrarySnapshot(t, ctx, database)
	var mu sync.Mutex
	probes := map[string]int{}
	var storageUnavailable atomic.Bool
	objectServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		path := r.URL.Path
		mu.Lock()
		probes[path]++
		mu.Unlock()
		if r.Method != http.MethodHead || !strings.HasPrefix(r.Header.Get("Authorization"), "AWS4-HMAC-SHA256 ") {
			t.Error("recommendations must use the existing signed HEAD adapter only")
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		if storageUnavailable.Load() {
			w.WriteHeader(http.StatusForbidden)
			return
		}
		size := 4096
		if path == "/probe-audio/radio/missing" {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		if path == "/probe-audio/radio/empty" {
			size = 0
		}
		w.Header().Set("Content-Length", strconv.Itoa(size))
		w.Header().Set("Content-Type", "audio/mpeg")
		w.Header().Set("ETag", `"radio-test"`)
		w.Header().Set("Last-Modified", time.Unix(0, 0).UTC().Format(http.TimeFormat))
	}))
	t.Cleanup(objectServer.Close)
	objects := playbackProbeStorage(t, objectServer.URL, objectServer.URL)
	library := db.NewLibraryRepository(database)
	s := newRadioWireServer(t, NewRadioHandlers(library, objects), NewPlaybackHandlers(db.NewTrackRepository(database), library, objects))
	token := signNearbyTestToken(t, owner, radioFixtureSecret)
	cross := signNearbyTestToken(t, other, radioFixtureSecret)
	body := fmt.Sprintf(`{"seedTrackIds":[%d,%d,%d],"excludeTrackIds":[%d],"limit":3}`, anchor, previous, foreign, queued)
	first := assertRadioWireIDs(t, s, token, body, []int64{close, fallback, olderMatch}, []radio.Reason{radio.HarmonicTempo, radio.SameArtist, radio.SameArtist})
	if raw := assertRadioWireIDs(t, s, token, body, []int64{close, fallback, olderMatch}, []radio.Reason{radio.HarmonicTempo, radio.SameArtist, radio.SameArtist}); raw != first {
		t.Fatal("identical reads produced different response bytes")
	}
	var projection radioResponse
	if err := json.Unmarshal([]byte(first), &projection); err != nil {
		t.Fatal(err)
	}
	if got := projection.Recommendations[1].Track; got.Title != "Corrected fallback" || got.Artist != "Displayed alias" || got.DurationMs != 180002 {
		t.Fatalf("ordinary Track projection=%+v", got)
	}
	t.Logf("canonical request: %s", body)
	t.Logf("canonical response: %s", strings.TrimSpace(first))
	mu.Lock()
	gotProbes := make(map[string]int, len(probes))
	for k, v := range probes {
		gotProbes[k] = v
	}
	mu.Unlock()
	wantProbes := map[string]int{}
	for _, key := range []string{"close", "fallback", "older-match", "missing", "empty"} {
		wantProbes["/probe-audio/radio/"+key] = 2
	}
	if !reflect.DeepEqual(gotProbes, wantProbes) {
		t.Fatalf("storage probed forbidden IDs or missed admissions: got %v want %v", gotProbes, wantProbes)
	}

	// The final track alone suffices; earlier context is not silently invented.
	assertRadioWireIDs(t, s, token, fmt.Sprintf(`{"seedTrackIds":[%d],"excludeTrackIds":[%d]}`, anchor, queued), []int64{close, fallback}, []radio.Reason{radio.HarmonicTempo, radio.SameArtist})
	assertRadioWireIDs(t, s, token, fmt.Sprintf(`{"seedTrackIds":[%d],"excludeTrackIds":[%d],"limit":1}`, anchor, queued), []int64{close}, []radio.Reason{radio.HarmonicTempo})
	assertRadioWireIDs(t, s, token, fmt.Sprintf(`{"seedTrackIds":[%d]}`, unrelated), nil, nil)
	assertRadioWireIDs(t, s, token, fmt.Sprintf(`{"seedTrackIds":[%d]}`, foreign), nil, nil)
	assertRadioWireIDs(t, s, cross, fmt.Sprintf(`{"seedTrackIds":[%d]}`, anchor), nil, nil)
	maxSeeds := strings.TrimSuffix(strings.Repeat(strconv.FormatInt(foreign, 10)+",", radio.MaxSeeds), ",")
	maxExcludes := strings.TrimSuffix(strings.Repeat("9223372036854775807,", radio.MaxExclusions), ",")
	wantReasons := make([]radio.Reason, radio.MaxLimit)
	for i := range wantReasons {
		wantReasons[i] = radio.HarmonicTempo
	}
	assertRadioWireIDs(t, s, cross, fmt.Sprintf(`{"seedTrackIds":[%s],"excludeTrackIds":[%s],"limit":%d}`, maxSeeds, maxExcludes, radio.MaxLimit), otherPositives[:radio.MaxLimit], wantReasons)

	storageUnavailable.Store(true)
	if status, _, raw := radioWirePost(t, s, radioRecommendationsPath, token, body); status != http.StatusServiceUnavailable || !strings.Contains(raw, `"code":"RADIO_UNAVAILABLE"`) || strings.Contains(raw, `"recommendations"`) {
		t.Fatalf("storage failure masqueraded as a recommendation: status=%d body=%s", status, raw)
	}
	storageUnavailable.Store(false)
	status, _, signed := radioWirePost(t, s, "/api/v1/playback/urls", token, fmt.Sprintf(`{"trackIds":[%d]}`, close))
	var issued PlaybackURLResponse
	if err := json.Unmarshal([]byte(signed), &issued); status != 200 || err != nil || len(issued.URLs) != 1 || issued.URLs[0].TrackID != close || !strings.Contains(issued.URLs[0].URL, "X-Amz-Signature=") {
		t.Fatalf("ordinary route did not sign exact rank-one ID (status=%d, decode=%v)", status, err)
	}
	if status, _, _ := radioWirePost(t, s, "/api/v1/playback/urls", cross, fmt.Sprintf(`{"trackIds":[%d]}`, close)); status != 404 {
		t.Fatalf("other account playback status=%d", status)
	}
	var readonly string
	if err := database.QueryRowContext(ctx, `SHOW default_transaction_read_only`).Scan(&readonly); err != nil || readonly != "on" {
		t.Fatalf("read-only connection witness=%q err=%v", readonly, err)
	}
	if after := membershipSnapshot(t, database); !reflect.DeepEqual(before, after) {
		t.Fatal("recommendation/signing changed database rows")
	}
	if after := radioLibrarySnapshot(t, ctx, database); beforeLibrary != after {
		t.Fatal("recommendation/signing changed membership")
	}
}

func newRadioWireServer(t *testing.T, h *RadioHandlers, playback *PlaybackHandlers) *httptest.Server {
	t.Helper()
	svc := auth.NewService(nil, nil, radioFixtureSecret)
	s := httptest.NewServer(NewRouterWithConfig(&RouterConfig{AuthService: svc, AuthHandlers: auth.NewHandlers(svc), RadioHandlers: h, PlaybackHandlers: playback, ResponseTransforms: true}))
	t.Cleanup(s.Close)
	return s
}

func radioWirePost(t *testing.T, s *httptest.Server, path, token, body string) (int, http.Header, string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 8*time.Second)
	defer cancel()
	r, err := http.NewRequestWithContext(ctx, http.MethodPost, s.URL+path, strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	r.Header.Set("Content-Type", "application/json")
	if token != "" {
		r.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := s.Client().Do(r)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	return resp.StatusCode, resp.Header, string(data)
}

func assertRadioWireIDs(t *testing.T, s *httptest.Server, token, body string, ids []int64, reasons []radio.Reason) string {
	t.Helper()
	status, headers, raw := radioWirePost(t, s, radioRecommendationsPath, token, body)
	if status != http.StatusOK || headers.Get("Cache-Control") != "private, no-store" || headers.Get("Content-Type") != "application/json" {
		t.Fatalf("status=%d headers=%v response=%s", status, headers, raw)
	}
	var got radioResponse
	if err := json.Unmarshal([]byte(raw), &got); err != nil || got.AlgorithmVersion != radio.Version || got.Recommendations == nil {
		t.Fatalf("invalid wire response: %s; err=%v", raw, err)
	}
	var gotIDs []int64
	var gotReasons []radio.Reason
	for _, m := range got.Recommendations {
		gotIDs = append(gotIDs, m.Track.ID)
		gotReasons = append(gotReasons, m.Reason)
	}
	if !slices.Equal(ids, gotIDs) || !slices.Equal(reasons, gotReasons) {
		t.Fatalf("ids/reasons=%v/%v want=%v/%v", gotIDs, gotReasons, ids, reasons)
	}
	for _, secretKey := range []string{`"storageKey"`, `"url"`, `"sourceRevision"`, `"userId"`} {
		if strings.Contains(raw, secretKey) {
			t.Fatalf("recommendation leaked %s", secretKey)
		}
	}
	return raw
}

func radioLibrarySnapshot(t *testing.T, ctx context.Context, database *db.DB) string {
	t.Helper()
	var value string
	if err := database.QueryRowContext(ctx, `SELECT COALESCE(jsonb_agg(to_jsonb(ul) ORDER BY user_id,track_id),'[]'::jsonb)::text FROM user_library ul`).Scan(&value); err != nil {
		t.Fatal(err)
	}
	return value
}
