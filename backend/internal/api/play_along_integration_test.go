package api

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/golang-jwt/jwt/v5"
	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/analyzer"
	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/storage"
)

const fixtureChart = `{"analyzer":"fixture","analyzer_version":"v1","duration_ms":16000,"segments":[{"start_ms":1000,"end_ms":3200,"symbol":"C"}]}`

func TestPlayAlongChordInputBounds(t *testing.T) {
	database := privateFenceTestDB(t)
	owner := seedMixUser(t, database, uuid.NewString()+"@example.test")
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), privateFenceSQLTimeout)
		defer cancel()
		if _, err := database.ExecContext(ctx, `DELETE FROM users WHERE id=$1`, owner); err != nil {
			t.Error(err)
		}
	})
	const version = "fixture-input-bounds"
	secret := uuid.NewString()
	token, err := jwt.NewWithClaims(jwt.SigningMethodHS256, auth.Claims{UserID: owner.String(), RegisteredClaims: jwt.RegisteredClaims{
		ExpiresAt: jwt.NewNumericDate(time.Now().Add(time.Minute)),
	}}).SignedString([]byte(secret))
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name     string
		sourceMS int
		size     int64
		eligible bool
	}{
		{"over-duration", analyzer.MaxChordDurationMS + 1, 128, false},
		{"over-bytes", 16000, analyzer.MaxChordSourceBytes + 1, false},
		{"inclusive-limits", analyzer.MaxChordDurationMS, analyzer.MaxChordSourceBytes, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), privateFenceSQLTimeout)
			defer cancel()
			key := storage.NewDownloadSourceKey(".wav")
			hash := "sha256:" + strings.Repeat("a", 64)
			var id int64
			// Use the stored source extent, not the shorter catalog fallback.
			if err := database.QueryRowContext(ctx, `INSERT INTO tracks (identity_hash,title,artist,source_type,
				storage_key,source_file_hash,file_size_bytes,duration_ms,source_url,metadata_provenance)
				VALUES ($1,'Chord input bounds','Fixture','youtube',$2,$3,$4,12000,$6,
					jsonb_build_object('raw_provider',jsonb_build_object('duration_ms',$5::integer,'source_url',$6::text))) RETURNING id`,
				uuid.NewString(), key, hash, tc.size, tc.sourceMS, "https://example.test/"+uuid.NewString()).Scan(&id); err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() {
				ctx, cancel := context.WithTimeout(context.Background(), privateFenceSQLTimeout)
				defer cancel()
				if _, err := database.ExecContext(ctx, `DELETE FROM tracks WHERE id=$1`, id); err != nil {
					t.Error(err)
				}
			})
			if _, err := database.ExecContext(ctx, `INSERT INTO user_library(user_id,track_id) VALUES($1,$2)`, owner, id); err != nil {
				t.Fatal(err)
			}
			var dispatches atomic.Int32
			jobs := make(chan db.PlayAlongSource, 1)
			h := NewPlayAlongHandlers(t.Context(), PlayAlongConfig{
				Repository: db.NewPlayAlongRepository(database, version),
				AnalyzeChords: func(ctx context.Context, source db.PlayAlongSource) (json.RawMessage, error) {
					dispatches.Add(1)
					jobs <- source
					<-ctx.Done()
					return nil, ctx.Err()
				},
			})
			t.Cleanup(h.Close)
			router := NewRouterWithConfig(&RouterConfig{AuthService: auth.NewService(nil, nil, secret), PlayAlongHandlers: h})
			path := fmt.Sprintf("/api/v1/tracks/%d/play-along", id)
			request := func(method, path, body string) *httptest.ResponseRecorder {
				r := httptest.NewRequest(method, path, strings.NewReader(body)).WithContext(ctx)
				r.Header.Set("Authorization", "Bearer "+token)
				r.Header.Set("Content-Type", "application/json")
				w := httptest.NewRecorder()
				router.ServeHTTP(w, r)
				if w.Header().Get("Content-Type") != "application/json" || w.Header().Get("Cache-Control") != "private, no-store" {
					t.Errorf("unexpected Play Along headers: %v", w.Header())
				}
				return w
			}
			read := request(http.MethodGet, path, "")
			var lane playAlongResponse
			if read.Code != http.StatusOK || json.Unmarshal(read.Body.Bytes(), &lane) != nil || lane.DurationMS != tc.sourceMS || len(lane.SourceRevision) != 64 {
				t.Fatalf("fixture did not present the intended immutable timeline: %d %s", read.Code, read.Body)
			}
			getState, postState, postStatus := "unavailable", "unavailable", http.StatusOK
			if tc.eligible {
				getState, postState, postStatus = "not_requested", "pending", http.StatusAccepted
			}
			if lane.Chords.Status != getState || len(lane.Chords.Chart) != 0 {
				t.Errorf("GET chord state %q, want %q", lane.Chords.Status, getState)
			}
			write := request(http.MethodPost, path+"/chords", fmt.Sprintf(`{"source_revision":%q}`, lane.SourceRevision))
			var chord playAlongChordResult
			if write.Code != postStatus || json.Unmarshal(write.Body.Bytes(), &chord) != nil || chord.Status != postState || len(chord.Chart) != 0 {
				t.Errorf("POST chord state: %d %s; want %d %s", write.Code, write.Body, postStatus, postState)
			}
			if tc.eligible {
				select {
				case got := <-jobs:
					if got.TrackID != id || got.Revision() != lane.SourceRevision || got.TimelineDurationMS() != tc.sourceMS || got.Size != tc.size {
						t.Error("worker did not receive the boundary source")
					}
				case <-time.After(2 * time.Second):
					t.Error("eligible source did not dispatch")
				}
			}
			h.Close() // Drain any erroneously admitted worker before checking side effects.
			if !tc.eligible {
				var row bool
				if err := database.QueryRowContext(ctx, `SELECT EXISTS(SELECT FROM track_play_along_chords WHERE track_id=$1 AND analyzer_version=$2)`, id, version).Scan(&row); err != nil || row || dispatches.Load() != 0 {
					t.Errorf("unsupported source created a claim or dispatched work: row=%v, dispatches=%d, err=%v", row, dispatches.Load(), err)
				}
			}
		})
	}
}

func TestPlayAlongAuthenticatedTimeline(t *testing.T) {
	database := privateFenceTestDB(t)
	owner, foreign := seedMixUser(t, database, uuid.NewString()+"@example.test"), seedMixUser(t, database, uuid.NewString()+"@example.test")
	objects := &fakePlaybackStorage{info: map[string]*storage.ObjectInfo{}}
	replacementKey := storage.NewDownloadSourceKey(".wav")
	objects.info[replacementKey] = &storage.ObjectInfo{Size: 128, ContentType: "audio/wav"}
	seed := func(title string, privateOwner any) int64 {
		t.Helper()
		ctx, cancel := context.WithTimeout(t.Context(), privateFenceSQLTimeout)
		defer cancel()
		var id int64
		hash := "sha256:" + strings.ReplaceAll(uuid.NewString()+uuid.NewString(), "-", "")
		key := storage.NewDownloadSourceKey(".wav")
		sourceType := "youtube"
		if privateOwner != nil {
			key = (db.PrivateImportIntent{OwnerID: privateOwner.(uuid.UUID), AttemptID: uuid.New()}).ObjectKey()
			sourceType = "library_upload"
		}
		sourceURL := "https://example.test/" + uuid.NewString()
		catalogDuration := 16000
		if privateOwner == nil {
			catalogDuration = 17000 // Matching must use the original source evidence instead.
		}
		err := database.QueryRowContext(ctx, `INSERT INTO tracks (identity_hash,title,artist,album,source_type,
			storage_key,source_file_hash,file_size_bytes,duration_ms,private_owner_id,source_url,metadata_provenance)
			VALUES ($1,$2,'Example','Example album',$8,$3,$4,128,$5,$6,$7,
				jsonb_build_object('raw_provider',jsonb_build_object('source_url',$7::text,'duration_ms',16000))) RETURNING id`,
			uuid.NewString(), title, key, hash, catalogDuration, privateOwner, sourceURL, sourceType).Scan(&id)
		if err != nil {
			t.Fatal(err)
		}
		objects.info[key] = &storage.ObjectInfo{Size: 128, ContentType: "audio/wav"}

		t.Cleanup(func() {
			ctx, cancel := context.WithTimeout(context.Background(), privateFenceSQLTimeout)
			defer cancel()
			if _, err := database.ExecContext(ctx, `DELETE FROM tracks WHERE id = $1`, id); err != nil {
				t.Error(err)
			}
		})
		if _, err := database.ExecContext(ctx, `INSERT INTO user_library(user_id,track_id) VALUES($1,$2)`, owner, id); err != nil {
			t.Fatal(err)
		}
		return id
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), privateFenceSQLTimeout)
		defer cancel()
		if _, err := database.ExecContext(ctx, `DELETE FROM users WHERE id IN ($1,$2)`, owner, foreign); err != nil {
			t.Error(err)
		}
	})
	shared, private := seed("Public fixture", nil), seed("Never send this title", owner)
	noReceipt := seed("Immutable fixture without an affirmative visibility receipt", nil)
	legacy := seed("Legacy fixture with previously accepted cues", nil)
	const nativeTitle, nativeArtist, nativeAlbum = "Source title", "Source credit", "Source album"
	fixtureCtx, stopFixture := context.WithTimeout(t.Context(), privateFenceSQLTimeout)
	defer stopFixture()
	if _, err := database.ExecContext(fixtureCtx, `UPDATE tracks SET play_along_lyric_source=jsonb_build_object(
  'provider','youtube','public',true,'source_url',source_url,'storage_key',storage_key,'sha256',source_file_hash,
  'size',file_size_bytes,'title',$2::text,'artist',$3::text,'album',$4::text,'duration_ms',16240) WHERE id=$1`, shared, nativeTitle, nativeArtist, nativeAlbum); err != nil {
		t.Fatal(err)
	}
	legacyKey := "tracks/youtube/" + uuid.NewString() + ".wav"
	objects.info[legacyKey] = &storage.ObjectInfo{Size: 128, ContentType: "audio/wav"}
	var legacyDigest string
	if err := database.QueryRowContext(fixtureCtx, `UPDATE tracks SET storage_key=$2::text, play_along_lyric_source=jsonb_build_object(
  'provider','youtube','public',true,'source_url',source_url,'storage_key',$2::text,'sha256',source_file_hash,
  'size',file_size_bytes,'title',$3::text,'artist',$4::text,'album',$5::text,'duration_ms',16240)
  WHERE id=$1 RETURNING source_file_hash`, legacy, legacyKey, nativeTitle, nativeArtist, nativeAlbum).Scan(&legacyDigest); err != nil {
		t.Fatal(err)
	}
	// The old server exposed this revision from just the key, digest and size.
	legacyRevision := fmt.Sprintf("%x", sha256.Sum256([]byte(fmt.Sprintf("play-along/v1/%d/%q/%q/%d", legacy, legacyKey, legacyDigest, 128))))
	if _, err := database.ExecContext(fixtureCtx, `INSERT INTO track_play_along_chords
  (track_id,source_revision,analyzer_version,claim,state,lease_until,chart)
  VALUES ($1,$2,'fixture-v1',$3,'ready',statement_timestamp()+interval '3 minutes',$4::jsonb)`, legacy, legacyRevision, uuid.New(), fixtureChart); err != nil {
		t.Fatal(err)
	}
	jobs := make(chan db.PlayAlongSource, 2)
	continueJob := make(chan struct{}, 2)
	var lyricCalls atomic.Int32
	var replaceDuringLookup, retireDuringLookup atomic.Bool
	repo := db.NewPlayAlongRepository(database, "fixture-v1")
	handlers := NewPlayAlongHandlers(t.Context(), PlayAlongConfig{
		Repository: repo,
		ResolveLyrics: func(ctx context.Context, source db.PlayAlongSource) PlayAlongLyricResult {
			lyricCalls.Add(1)
			native, ok := source.NativeLyricSource()
			if !ok || native.Title != nativeTitle || native.Artist != nativeArtist || native.Album != nativeAlbum || native.DurationMS != 16240 || native.Title == source.Title {
				t.Errorf("lyric admission did not retain independent source evidence: %+v", native)
			}
			if retireDuringLookup.Swap(false) {
				if _, err := database.ExecContext(ctx, `UPDATE tracks SET metadata_user_edited=true WHERE id=$1`, source.TrackID); err != nil {
					t.Error(err)
				}
			}
			if replaceDuringLookup.Swap(false) {
				if _, err := database.ExecContext(ctx, `UPDATE tracks SET title = title || ' (new signature)' WHERE id=$1`, source.TrackID); err != nil {
					t.Error(err)
				}
			}
			return PlayAlongLyricResult{Status: "ready", Cues: json.RawMessage(`{"timing":"word","lines":[{"start_ms":900,"end_ms":1600,"text":"音楽","words":[{"start_ms":900,"end_ms":1600,"text":"音楽"}]}]}`)}
		},
		AnalyzeChords: func(ctx context.Context, s db.PlayAlongSource) (json.RawMessage, error) {
			jobs <- s
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-continueJob:
				return json.RawMessage(fixtureChart), nil
			}
		},
	})
	t.Cleanup(handlers.Close)
	secret := uuid.NewString()
	authService := auth.NewService(nil, nil, secret)
	server := httptest.NewServer(NewRouterWithConfig(&RouterConfig{
		AuthService: authService, PlayAlongHandlers: handlers, ResponseTransforms: true,
		PlaybackHandlers: NewPlaybackHandlers(db.NewTrackRepository(database), db.NewLibraryRepository(database), objects),
	}))
	t.Cleanup(server.Close)
	client := server.Client()
	client.Timeout = 4 * time.Second
	path := func(id int64) string { return fmt.Sprintf("/api/v1/tracks/%d/play-along", id) }
	token := func(user uuid.UUID) string {
		t.Helper()
		signed, err := jwt.NewWithClaims(jwt.SigningMethodHS256, auth.Claims{UserID: user.String(), RegisteredClaims: jwt.RegisteredClaims{
			ExpiresAt: jwt.NewNumericDate(time.Now().Add(time.Minute)),
		}}).SignedString([]byte(secret))
		if err != nil {
			t.Fatal(err)
		}
		return signed
	}
	ownerToken, foreignToken := token(owner), token(foreign)
	request := func(method, route, bearer, body string, status int) []byte {
		t.Helper()
		req, err := http.NewRequestWithContext(t.Context(), method, server.URL+route, strings.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Authorization", "Bearer "+bearer)
		req.Header.Set("Content-Type", "application/json")
		res, err := client.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		b, err := io.ReadAll(io.LimitReader(res.Body, 1<<20))
		if err != nil || res.StatusCode != status || (strings.Contains(route, "/play-along") && res.Header.Get("Cache-Control") != "private, no-store") {
			t.Fatalf("%s %s: got %d %s %q (%v), want %d private,no-store", method, route, res.StatusCode, b, res.Header.Get("Cache-Control"), err, status)
		}
		return b
	}
	get := func(id int64, revision string) playAlongResponse {
		t.Helper()
		route := path(id)
		if revision != "" {
			route += "?lyrics=resolve&source_revision=" + revision
		}
		var response playAlongResponse
		if err := json.Unmarshal(request(http.MethodGet, route, ownerToken, "", http.StatusOK), &response); err != nil {
			t.Fatal(err)
		}
		return response
	}
	playbackItem := func(id int64) PlaybackURLItem {
		t.Helper()
		var response PlaybackURLResponse
		raw := request(http.MethodPost, "/api/v1/playback/urls", ownerToken, fmt.Sprintf(`{"trackIds":[%d]}`, id), http.StatusOK)
		if json.Unmarshal(raw, &response) != nil || len(response.URLs) != 1 || response.URLs[0].URL == "" || response.URLs[0].SizeBytes != 128 || strings.Contains(string(raw), "sha256:") {
			t.Fatalf("playback descriptor did not serve stored audio: %s", raw)
		}
		return response.URLs[0]
	}
	playbackRevision := func(id int64) string {
		t.Helper()
		item := playbackItem(id)
		if len(item.SourceRevision) != 64 {
			t.Fatalf("playback descriptor did not bind immutable track %d", id)
		}
		return item.SourceRevision
	}
	start := func(id int64, revision string, status int) {
		t.Helper()
		request(http.MethodPost, path(id)+"/chords", ownerToken, fmt.Sprintf(`{"source_revision":%q}`, revision), status)
	}
	waitJob := func() db.PlayAlongSource {
		t.Helper()
		select {
		case source := <-jobs:
			return source
		case <-time.After(2 * time.Second):
			t.Fatal("chord worker did not receive committed source")
			return db.PlayAlongSource{}
		}
	}

	request(http.MethodGet, path(shared)+"?lyrics=resolve", foreignToken, "", http.StatusNotFound)
	request(http.MethodGet, path(private)+"?lyrics=resolve", foreignToken, "", http.StatusNotFound)
	if got := get(noReceipt, playbackRevision(noReceipt)); got.Lyrics.Status != "unavailable" || lyricCalls.Load() != 0 {
		t.Fatalf("missing provenance must not authorize outbound lyrics, status=%s calls=%d", got.Lyrics.Status, lyricCalls.Load())
	}
	if item := playbackItem(legacy); item.SourceRevision != "" {
		t.Fatal("legacy playback must work without asserting byte custody")
	}
	if got := get(legacy, legacyRevision); got.SourceRevision != "" || got.Lyrics.Status != "unavailable" || len(got.Lyrics.Cues) != 0 ||
		got.Chords.Status != "unavailable" || len(got.Chords.Chart) != 0 || lyricCalls.Load() != 0 {
		t.Fatalf("legacy stored digest allowed old cues or outbound lyrics: %+v calls=%d", got, lyricCalls.Load())
	}
	start(legacy, legacyRevision, http.StatusConflict)
	bare := get(shared, "")
	// The byte-bound probed extent takes precedence over the raw provider's 16000 ms.
	if bare.DurationMS != 16240 || bare.Lyrics.Status != "not_requested" || bare.Chords.Status != "not_requested" || bare.SourceRevision != playbackRevision(shared) ||
		len(bare.LyricRevision) != 64 || bare.LyricRevision == bare.SourceRevision {
		t.Fatalf("wrong passive timeline: %+v", bare)
	}
	request(http.MethodGet, path(shared)+"?lyrics=resolve", ownerToken, "", http.StatusConflict)
	withLyrics := get(shared, bare.SourceRevision)
	if withLyrics.Lyrics.Status != "ready" || withLyrics.LyricRevision != bare.LyricRevision || !strings.Contains(string(withLyrics.Lyrics.Cues), `"start_ms":900`) ||
		get(private, playbackRevision(private)).Lyrics.Status != "unavailable" || lyricCalls.Load() != 1 {
		t.Fatal("lyrics slots must retain timed text and not resolve private or passive reads")
	}
	replaceDuringLookup.Store(true)
	changed := get(shared, bare.SourceRevision)
	if changed.Lyrics.Status != "retryable" || len(changed.Lyrics.Cues) != 0 || changed.SourceRevision != bare.SourceRevision ||
		changed.LyricRevision == bare.LyricRevision || lyricCalls.Load() != 2 {
		t.Fatalf("an in-flight lookup must retire only lyrics after metadata changes: %+v", changed)
	}
	request(http.MethodPost, path(shared)+"/chords", ownerToken, `{"source_revision":"`+strings.Repeat("A", 64)+`"}`, http.StatusBadRequest)
	request(http.MethodPost, path(shared)+"/chords", foreignToken, fmt.Sprintf(`{"source_revision":%q}`, bare.SourceRevision), http.StatusNotFound)
	start(shared, bare.SourceRevision, http.StatusAccepted)
	active := waitJob()
	if active.TrackID != shared || active.Size != 128 || active.SHA256 == "" || active.Revision() != bare.SourceRevision || active.TimelineDurationMS() != bare.DurationMS {
		t.Fatal("chord caller did not bind canonical source metadata")
	}
	claimCtx, cancelClaim := context.WithTimeout(t.Context(), privateFenceSQLTimeout)
	defer cancelClaim()
	peer := db.NewPlayAlongRepository(database, "fixture-v1")
	if claim, err := peer.Claim(claimCtx, owner, active); err != nil || claim != uuid.Nil {
		t.Fatalf("a concurrent process could claim an already pending source: %v", err)
	}
	start(shared, bare.SourceRevision, http.StatusAccepted)
	if pending := get(shared, ""); pending.Chords.Status != "pending" || len(pending.Chords.Chart) != 0 || lyricCalls.Load() != 2 {
		t.Fatal("polling must expose a pending chart without repeating lyric I/O")
	}
	continueJob <- struct{}{}
	deadline := time.Now().Add(3 * time.Second)
	for {
		ready := get(shared, "")
		if ready.Chords.Status == "ready" {
			var chart struct{ Segments []struct{ Symbol string } }
			if json.Unmarshal(ready.Chords.Chart, &chart) != nil || len(chart.Segments) != 1 || chart.Segments[0].Symbol != "C" || strings.Contains(string(ready.Chords.Chart), active.StorageKey) {
				t.Fatalf("wrong ready chart: %s", ready.Chords.Chart)
			}
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("expected chart to be persisted, got %q", ready.Chords.Status)
		}
		time.Sleep(15 * time.Millisecond)
	}
	start(shared, bare.SourceRevision, http.StatusOK)
	retireDuringLookup.Store(true)
	retired := get(shared, bare.SourceRevision)
	if retired.Lyrics.Status != "unavailable" || len(retired.Lyrics.Cues) != 0 || retired.SourceRevision != bare.SourceRevision || retired.DurationMS != bare.DurationMS ||
		retired.LyricRevision == changed.LyricRevision || retired.Chords.Status != "ready" || lyricCalls.Load() != 3 {
		t.Fatalf("ineligibility must retire lyrics but keep same-byte charts: %+v", retired)
	}
	if passive := get(shared, bare.SourceRevision); passive.Lyrics.Status != "unavailable" || passive.LyricRevision != retired.LyricRevision || lyricCalls.Load() != 3 {
		t.Fatalf("retired evidence must not dispatch again: %+v", passive)
	}
	_, otherVersion, err := db.NewPlayAlongRepository(database, "fixture-v2").Get(claimCtx, owner, shared)
	if err != nil || otherVersion.State != db.PlayAlongChordNotRequested || otherVersion.Chart != nil {
		t.Fatalf("new analyzer version must not reuse old chart: %+v / %v", otherVersion, err)
	}
	verifyMaximumChordJSONB(t, database, owner, seed("Maximum chart fixture", nil))
	select {
	case <-jobs:
		t.Fatal("repeat request ran the worker again")
	default:
	}

	ctx, cancel := context.WithTimeout(t.Context(), privateFenceSQLTimeout)
	defer cancel()
	if _, err := database.ExecContext(ctx, `UPDATE tracks SET storage_key=$2 WHERE id=$1`, shared, replacementKey); err != nil {
		t.Fatal(err)
	}
	start(shared, bare.SourceRevision, http.StatusConflict)
	fresh := get(shared, "")
	if fresh.SourceRevision == bare.SourceRevision || fresh.SourceRevision != playbackRevision(shared) || fresh.Chords.Status != "not_requested" || len(fresh.Chords.Chart) != 0 {
		t.Fatal("replaced source inherited old chart")
	}
	start(shared, fresh.SourceRevision, http.StatusAccepted)
	if source := waitJob(); source.Revision() != fresh.SourceRevision {
		t.Fatal("replacement job acquired wrong source")
	}
	if _, err := database.ExecContext(ctx, `DELETE FROM user_library WHERE user_id=$1 AND track_id=$2`, owner, shared); err != nil {
		t.Fatal(err)
	}
	continueJob <- struct{}{}
	request(http.MethodGet, path(shared), ownerToken, "", http.StatusNotFound)
	deadline = time.Now().Add(3 * time.Second)
	for {
		var state string
		var chart []byte
		if err := database.QueryRowContext(ctx, `SELECT state, chart FROM track_play_along_chords WHERE track_id=$1 AND analyzer_version='fixture-v1'`, shared).Scan(&state, &chart); err != nil {
			t.Fatal(err)
		}
		if state == "failed" && chart == nil {
			break
		}
		if state == "ready" || time.Now().After(deadline) {
			t.Fatalf("revoked result was not safely retired: state=%q chart=%s", state, chart)
		}
		time.Sleep(15 * time.Millisecond)
	}
}

func verifyMaximumChordJSONB(t *testing.T, database *db.DB, owner uuid.UUID, trackID int64) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), privateFenceSQLTimeout)
	defer cancel()
	const duration = analyzer.MaxChordDurationMS
	if _, err := database.ExecContext(ctx, `UPDATE tracks SET duration_ms=$2, metadata_provenance=NULL WHERE id=$1`, trackID, duration); err != nil {
		t.Fatal(err)
	}
	version := strings.Repeat("v", 64)
	repo := db.NewPlayAlongRepository(database, version)
	source, _, err := repo.Get(ctx, owner, trackID)
	if err != nil {
		t.Fatal(err)
	}
	chart := analyzer.ChordChart{Analyzer: analyzer.ChordAnalyzerName, AnalyzerVersion: version, DurationMS: duration, SourceSHA256: source.SHA256}
	// Every decimal coordinate is six digits (maximum possible); use a
	// longest legal symbol, max segment count and max model-version length.
	for i := range analyzer.MaxChordSegments {
		start := duration - analyzer.MaxChordSegments + i
		chart.Segments = append(chart.Segments, analyzer.ChordSegment{StartMS: start, EndMS: start + 1, Symbol: "C#m7b5/G#"})
	}
	if err := chart.ValidateFor(analyzer.ChordRequest{StorageKey: source.StorageKey, SourceSHA256: source.SHA256, SourceBytes: source.Size, DurationMS: source.TimelineDurationMS()}); err != nil {
		t.Fatal(err)
	}
	wire, err := chart.PublicJSON()
	if err != nil {
		t.Fatal(err)
	}
	claim, err := repo.Claim(ctx, owner, source)
	if err != nil || claim == uuid.Nil {
		t.Fatalf("claim maximum chart: %v", err)
	}
	if err := repo.Finish(ctx, owner, source, claim, wire); err != nil {
		t.Fatalf("maximum canonical chart does not fit the actual JSONB constraint: %v", err)
	}
	_, saved, err := repo.Get(ctx, owner, trackID)
	var stored int
	if queryErr := database.QueryRowContext(ctx, `SELECT octet_length(chart::text) FROM track_play_along_chords WHERE track_id=$1 AND analyzer_version=$2`, trackID, version).Scan(&stored); queryErr != nil {
		t.Fatal(queryErr)
	}
	var readback analyzer.ChordChart
	if err != nil || saved.State != db.PlayAlongChordReady || stored != len(saved.Chart) || stored > db.PlayAlongChartMaxBytes ||
		json.Unmarshal(saved.Chart, &readback) != nil || len(readback.Segments) != analyzer.MaxChordSegments || readback.SourceSHA256 != "" {
		t.Fatalf("maximum chart readback: state=%s bytes=%d segments=%d err=%v", saved.State, stored, len(readback.Segments), err)
	}
	t.Logf("max canonical chart: %d segments, %d compact bytes, %d PostgreSQL JSONB text bytes (cap %d)", len(readback.Segments), len(wire), stored, db.PlayAlongChartMaxBytes)
}
