package api

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/stems"
	"github.com/openmusicplayer/backend/internal/storage"
)

func TestStemsPlaybackRevisionDoesNotFallBackToLegacySigning(t *testing.T) {
	row := downloadableStemRow(t)
	var artifacts stems.Artifacts
	if err := json.Unmarshal(row.ArtifactsJSON, &artifacts); err != nil {
		t.Fatal(err)
	}
	store := &stemDownloadStore{sizes: map[string]int64{}}
	for _, member := range artifacts.Objects {
		store.sizes[member.Key] = member.Bytes
	}
	router := newStemsTestRouter(NewStemsHandlers(&fakeStemsRepo{getRow: &row}, nil,
		&fakeStemsTrackRepo{track: stemsTestTrack(), sourceHash: row.SourceFileHash},
		&fakeStemsLibraryRepo{inLibrary: true}, store))
	rec := serveStemsRoute(t, router, http.MethodGet, "?includeUrls=1&sourceRevision="+strings.Repeat("a", 64), true)
	body := decodeStemsBody(t, rec)
	if rec.Code != http.StatusServiceUnavailable || rec.Header().Get("Cache-Control") != "no-store" || len(store.signed) != 0 || len(body) != 2 || body["code"] != "STEMS_REVISION_UNAVAILABLE" {
		t.Fatalf("unwired revision scope fell back: status=%d signed=%v body=%s", rec.Code, store.signed, rec.Body.String())
	}
	// Reject malformed raw queries even without opt-in, but keep valid legacy signing.
	rec = serveStemsRoute(t, router, http.MethodGet, "?includeUrls=1&unrelated=%XX", true)
	requireStemRevisionRefusal(t, rec, http.StatusBadRequest, "INVALID_REQUEST")
	if len(store.signed) != 0 {
		t.Fatal("malformed raw query without opt-in reached legacy signing")
	}
	rec = serveStemsRoute(t, router, http.MethodGet, "?includeUrls=1", true)
	body = decodeStemsBody(t, rec)
	_, hasRevision := body["publicationSourceRevision"]
	if rec.Code != http.StatusOK || len(store.signed) != len(artifacts.Objects) || hasRevision || body["memberDownloads"] == nil {
		t.Fatalf("legacy status=%d signed=%d body=%s", rec.Code, len(store.signed), rec.Body.String())
	}
}

// Driver fixture for the SQL/transaction boundary, not a PostgreSQL emulator.
// The real repository and registered routes execute above this layer. Model
// PostgreSQL's documented locking-read rejection when an original row version
// changed during the storage call, independently of restored semantic values.
type stemRevisionDB struct {
	t                                                   *testing.T
	owner, privateOwner                                 uuid.UUID
	key, hash                                           string
	size                                                int64
	owned                                               bool
	row                                                 db.TrackStems
	trackVersion, membershipVersion, publicationVersion int
	commitErr                                           error
}

// The timeline is not row state: database/sql can record an asynchronous
// rollback while the test is observing events from SQL and storage.
type stemRevisionEvents struct {
	mu     sync.Mutex
	events []string
}

func (e *stemRevisionEvents) record(event string) {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.events = append(e.events, event)
}

func (e *stemRevisionEvents) snapshot() []string {
	e.mu.Lock()
	defer e.mu.Unlock()
	return slices.Clone(e.events)
}

func (e *stemRevisionEvents) reset() {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.events = nil
}

type stemRevisionConnector struct {
	state  *stemRevisionDB
	events *stemRevisionEvents
}

func (c stemRevisionConnector) Connect(context.Context) (driver.Conn, error) {
	return &stemRevisionConn{state: c.state, events: c.events}, nil
}
func (stemRevisionConnector) Driver() driver.Driver { return nil }

type stemRevisionConn struct {
	state    *stemRevisionDB
	events   *stemRevisionEvents
	snapshot stemRevisionDB
	step     int
}

func (*stemRevisionConn) Prepare(string) (driver.Stmt, error) {
	return nil, errors.New("unexpected Prepare")
}
func (*stemRevisionConn) Close() error { return nil }
func (*stemRevisionConn) Begin() (driver.Tx, error) {
	return nil, errors.New("expected explicit transaction options")
}
func (c *stemRevisionConn) BeginTx(ctx context.Context, opts driver.TxOptions) (driver.Tx, error) {
	if opts.Isolation != driver.IsolationLevel(sql.LevelRepeatableRead) || opts.ReadOnly {
		c.state.t.Errorf("transaction fence options = %+v", opts)
	}
	if deadline, ok := ctx.Deadline(); !ok || time.Until(deadline) > 5*time.Second {
		c.state.t.Error("unbounded publication transaction")
	}
	c.step = 0
	c.events.record("begin")
	return c, nil
}
func (c *stemRevisionConn) QueryContext(_ context.Context, query string, args []driver.NamedValue) (driver.Rows, error) {
	q := strings.Join(strings.Fields(query), " ")
	c.step++
	if c.step == 1 || c.step == 3 {
		const eligibility = "FROM tracks t JOIN user_library ul ON ul.track_id = t.id JOIN track_stems s ON s.track_id = t.id WHERE ul.user_id = $1 AND t.id = $2 AND (t.private_owner_id IS NULL OR t.private_owner_id = $1) AND s.channel_set = $3 AND s.stem_model_version = $4"
		if !strings.Contains(q, eligibility) || len(args) != 4 || args[1].Value != c.state.row.TrackID || args[2].Value != stems.DefaultChannelSet || args[3].Value != stems.StemModelVersionStems5 {
			c.state.t.Errorf("unowned or wrong identity query: %s %v", q, args)
			return nil, errors.New("bad eligibility")
		}
	}
	switch c.step {
	case 1:
		c.snapshot = *c.state
		c.events.record("snapshot")
		if !strings.HasPrefix(q, "SELECT s.id, COALESCE(t.storage_key, ''), t.source_file_hash, COALESCE(t.file_size_bytes, 0), t.private_owner_id IS NOT NULL, ul.xmin::text || ':' || ul.ctid::text || ':' || s.xmin::text || ':' || s.ctid::text ") || strings.Contains(q, "FOR SHARE") {
			c.state.t.Errorf("expected initial unlocked rendition join, got %s", q)
		}
		if !c.snapshot.owned || c.snapshot.row.ID == 0 || args[0].Value != c.snapshot.owner.String() || (c.snapshot.privateOwner != uuid.Nil && args[0].Value != c.snapshot.privateOwner.String()) {
			return &stemRevisionRows{n: 6}, nil
		}
		return revisionRow(c.snapshot.row.ID, c.snapshot.key, c.snapshot.hash, c.snapshot.size, c.snapshot.privateOwner != uuid.Nil, fmt.Sprintf("%d:%d", c.snapshot.membershipVersion, c.snapshot.publicationVersion)), nil
	case 2:
		c.events.record("worker-row")
		if !strings.Contains(q, "FROM track_stems WHERE id = $1") || len(args) != 1 || args[0].Value != c.snapshot.row.ID {
			c.state.t.Errorf("worker row escaped joined snapshot: %s %v", q, args)
		}
		return revisionWorkerRow(c.snapshot.row), nil
	case 3:
		c.events.record("lock")
		if !strings.HasSuffix(q, "FOR SHARE OF t, ul, s") || !strings.HasPrefix(q, "SELECT s.id FROM tracks") {
			c.state.t.Errorf("missing final all-row non-key write fence: %s", q)
			return nil, errors.New("bad row lock")
		}
		if c.state.trackVersion != c.snapshot.trackVersion || c.state.membershipVersion != c.snapshot.membershipVersion || c.state.publicationVersion != c.snapshot.publicationVersion {
			return nil, &pq.Error{Code: "40001"}
		}
		return revisionRow(c.snapshot.row.ID), nil
	default:
		return nil, errors.New("unexpected publication query")
	}
}
func (c *stemRevisionConn) Commit() error {
	c.events.record("commit")
	if c.step != 3 {
		c.state.t.Error("committed without the final row locks")
	}
	return c.state.commitErr
}
func (c *stemRevisionConn) Rollback() error { c.events.record("rollback"); return nil }

type stemRevisionRows struct {
	values []driver.Value
	n      int
}

func revisionWorkerRow(row db.TrackStems) driver.Rows {
	return revisionRow(row.ID, row.TrackID, row.ChannelSet, row.StemModelVersion, int64(row.SchemaVersion), row.Status,
		row.SourceFileHash, row.SourceStorageKey, []byte(row.ArtifactsJSON), []byte(row.ProvenanceJSON), nil,
		row.RequestedAt, nil, row.CompletedAt.Time, row.CreatedAt, row.UpdatedAt, row.Generation, row.AttemptID, []byte(row.PublishedManifestJSON))
}

func revisionRow(values ...driver.Value) *stemRevisionRows {
	return &stemRevisionRows{values: values, n: len(values)}
}
func (r *stemRevisionRows) Columns() []string { return make([]string, r.n) }
func (*stemRevisionRows) Close() error        { return nil }
func (r *stemRevisionRows) Next(dest []driver.Value) error {
	if r.values == nil {
		return io.EOF
	}
	copy(dest, r.values)
	r.values = nil
	return nil
}

type heldStemRevisionStorage struct {
	stemDownloadStore
	events           *stemRevisionEvents
	holdEvent        string
	entered, release chan struct{}
}

func (s *heldStemRevisionStorage) enter(ctx context.Context, event string) {
	s.events.record(event)
	if event == s.holdEvent {
		close(s.entered)
		select {
		case <-s.release:
		case <-ctx.Done():
		}
	}
}
func (s *heldStemRevisionStorage) StatObject(ctx context.Context, key string) (*storage.ObjectInfo, error) {
	s.enter(ctx, "stat:"+key)
	return s.stemDownloadStore.StatObject(ctx, key)
}
func (s *heldStemRevisionStorage) PresignGetObject(ctx context.Context, key string, ttl time.Duration) (string, error) {
	s.enter(ctx, "sign:"+key)
	return s.stemDownloadStore.PresignGetObject(ctx, key, ttl)
}

func stemRevisionFixtureData(t *testing.T, private bool) (*stemRevisionDB, *heldStemRevisionStorage, []stems.Member) {
	t.Helper()
	state := &stemRevisionDB{t: t, owner: uuid.New(), key: storage.NewDownloadSourceKey("wav"), size: 2048, owned: true}
	if private {
		state.privateOwner = state.owner
		state.key = (db.PrivateImportIntent{OwnerID: state.owner, AttemptID: uuid.New()}).ObjectKey()
	}
	state.row = downloadableStemRow(t)
	state.row.ID, state.row.AttemptID = 701, "current-worker-attempt"
	state.hash = state.row.SourceFileHash
	state.row.SourceStorageKey = state.key
	var m stems.Manifest
	if err := json.Unmarshal(state.row.PublishedManifestJSON, &m); err != nil {
		t.Fatal(err)
	}
	m.SourceStorageKey = state.key
	state.row.PublishedManifestJSON, _ = json.Marshal(m)
	var a stems.Artifacts
	if err := json.Unmarshal(m.Artifacts, &a); err != nil {
		t.Fatal(err)
	}
	store := &heldStemRevisionStorage{events: &stemRevisionEvents{}, stemDownloadStore: stemDownloadStore{sizes: map[string]int64{state.key: state.size}}}
	for _, member := range a.Objects {
		store.sizes[member.Key] = member.Bytes
	}
	return state, store, a.Objects
}

func stemRevisionFixture(t *testing.T, private bool) (*stemRevisionDB, *heldStemRevisionStorage, *Router, []stems.Member) {
	t.Helper()
	state, store, members := stemRevisionFixtureData(t, private)
	raw := sql.OpenDB(stemRevisionConnector{state: state, events: store.events})
	raw.SetMaxOpenConns(1)
	t.Cleanup(func() { _ = raw.Close() })
	track := &db.Track{ID: 42, StorageKey: sql.NullString{String: state.key, Valid: true},
		FileSizeBytes: sql.NullInt64{Int64: state.size, Valid: true}, StoredSourceSHA256: state.hash, Private: private}
	library := &fakeStemsLibraryRepo{inLibrary: true}
	repo := db.NewTrackStemsRepository(&db.DB{DB: raw})
	return state, store, NewRouterWithConfig(&RouterConfig{
		AuthHandlers: auth.NewHandlers(nil), AuthService: auth.NewService(nil, nil, stemsRouteTestSecret),
		StemsHandlers:    NewStemsHandlers(repo, nil, &fakeStemsTrackRepo{track: track, sourceHash: state.hash}, library, store),
		PlaybackHandlers: NewPlaybackHandlers(&fakePlaybackTrackRepo{tracks: map[int64]*db.Track{42: track}}, library, store),
	}), members
}

func stemRevisionRequest(t *testing.T, method, path, body string, owner uuid.UUID) *http.Request {
	t.Helper()
	req := httptest.NewRequest(method, path, strings.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	if owner != uuid.Nil {
		req.Header.Set("Authorization", "Bearer "+signedDJLineupToken(t, stemsRouteTestSecret, owner))
	}
	return req
}

func requireStemRevisionRefusal(t *testing.T, rec *httptest.ResponseRecorder, status int, code string) {
	t.Helper()
	body := decodeStemsBody(t, rec)
	if rec.Code != status || rec.Header().Get("Cache-Control") != "no-store" || rec.Header().Get("Content-Type") != "application/json" || len(body) != 2 || body["code"] != code || body["message"] == nil {
		t.Fatalf("status=%d headers=%v body=%s", rec.Code, rec.Header(), rec.Body.String())
	}
}

func TestStemsPlaybackRevisionMatchesRegisteredPlaybackDescriptor(t *testing.T) {
	for _, name := range []string{"shared", "private"} {
		t.Run(name, func(t *testing.T) {
			state, store, router, members := stemRevisionFixture(t, name == "private")
			play := httptest.NewRecorder()
			router.ServeHTTP(play, stemRevisionRequest(t, http.MethodPost, "/api/v1/playback/urls", `{"trackIds":[42]}`, state.owner))
			var playback PlaybackURLResponse
			if err := json.Unmarshal(play.Body.Bytes(), &playback); err != nil || play.Code != 200 || len(playback.URLs) != 1 || !stems.ValidSHA256(playback.URLs[0].SourceRevision) {
				t.Fatalf("playback response %d %s (%v)", play.Code, play.Body.String(), err)
			}
			revision := playback.URLs[0].SourceRevision
			for _, urls := range []bool{false, true} {
				store.events.reset()
				store.signed = nil
				query := "?sourceRevision=" + revision
				if urls {
					query += "&includeUrls=1"
				}
				rec := httptest.NewRecorder()
				router.ServeHTTP(rec, stemRevisionRequest(t, http.MethodGet, "/api/v1/tracks/42/stems"+query, "", state.owner))
				var body StemsStatusResponse
				if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil || rec.Code != 200 || rec.Header().Get("Cache-Control") != "no-store" || body.PublicationSourceRevision != revision || body.Generation != state.row.Generation || body.SourceFileHash != state.hash || body.Status != db.StemsStatusReady {
					t.Fatalf("qualified response %d %s (%v)", rec.Code, rec.Body.String(), err)
				}
				want := []string{"begin", "snapshot", "worker-row", "stat:" + state.key}
				if urls {
					if len(body.MemberDownloads) != len(members) || len(store.signed) != len(members) {
						t.Fatalf("member signs: %v / %v", body.MemberDownloads, store.signed)
					}
					for _, m := range members {
						want = append(want, "stat:"+m.Key)
					}
					for i, m := range members {
						want = append(want, "sign:"+m.Key)
						d := body.MemberDownloads[i]
						if d.Key != m.Key || d.SHA256 != m.SHA256 || d.Bytes != m.Bytes || d.Channel != m.Channel || d.URL != "https://objects.invalid/"+m.Key || d.ExpiresAt.IsZero() {
							t.Fatalf("wrong member %v", d)
						}
					}
				} else if len(body.MemberDownloads) != 0 || len(store.signed) != 0 {
					t.Fatal("revision-only read signed a URL")
				}
				want = append(want, "lock", "commit")
				if got := store.events.snapshot(); !slices.Equal(got, want) {
					t.Fatalf("unexpected ordering: %v want %v", got, want)
				}
				for key := range decodeStemsBody(t, rec) {
					if strings.Contains(strings.ToLower(key), "grant") || strings.Contains(strings.ToLower(key), "align") {
						t.Fatalf("fictitious live admission field %q", key)
					}
				}
			}
		})
	}
}

func TestStemsPlaybackRevisionRejectsUnqualifiedInputs(t *testing.T) {
	for _, tc := range []struct {
		name   string
		status int
		code   string
	}{
		{"empty", 400, "INVALID_REQUEST"}, {"duplicate", 400, "INVALID_REQUEST"},
		{"uppercase", 400, "INVALID_REQUEST"}, {"digest", 400, "INVALID_REQUEST"},
		{"bad-escape", 400, "INVALID_REQUEST"}, {"duplicate-urls", 400, "INVALID_REQUEST"},
		{"wrong-revision", 409, "STEMS_SOURCE_CHANGED"}, {"legacy-key", 409, "STEMS_SOURCE_CHANGED"},
		{"same-digest-replacement-key", 409, "STEMS_SOURCE_CHANGED"},
		{"no-membership", 404, "TRACK_NOT_FOUND"}, {"other-account", 404, "TRACK_NOT_FOUND"},
		{"other-private-owner", 404, "TRACK_NOT_FOUND"}, {"missing-publication", 404, "TRACK_NOT_FOUND"},
		{"wrong-worker-key", 409, "STEMS_MANIFEST_INVALID"}, {"wrong-generation", 409, "STEMS_MANIFEST_INVALID"},
		{"no-attempt", 409, "STEMS_MANIFEST_INVALID"}, {"pending", 409, "STEMS_NOT_READY"},
		{"missing-source-object", 409, "STEMS_SOURCE_CHANGED"}, {"wrong-source-size", 409, "STEMS_SOURCE_CHANGED"},
		{"missing-member-object", 409, "STEMS_MEMBER_UNAVAILABLE"}, {"wrong-member-size", 409, "STEMS_MEMBER_UNAVAILABLE"},
		{"sign-error", 503, "STEMS_DOWNLOAD_UNAVAILABLE"}, {"commit-error", 503, "STEMS_REVISION_UNAVAILABLE"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			state, store, router, members := stemRevisionFixture(t, tc.name == "other-private-owner")
			source := db.StoredPlaybackRevision(42, state.key, state.hash, state.size, state.privateOwner)
			user, query := state.owner, "?includeUrls=1&sourceRevision="+source
			wantSigns := 0
			switch tc.name {
			case "empty":
				query = "?includeUrls=1&sourceRevision="
			case "duplicate":
				query += "&sourceRevision=" + source
			case "uppercase":
				query = "?includeUrls=1&sourceRevision=" + strings.ToUpper(source)
			case "digest":
				query = "?includeUrls=1&sourceRevision=" + state.hash
			case "bad-escape":
				query = "?includeUrls=1&sourceRevision=%XX"
			case "duplicate-urls":
				query += "&includeUrls=0"
			case "wrong-revision":
				query = "?includeUrls=1&sourceRevision=" + strings.Repeat("b", 64)
			case "legacy-key":
				state.key = "tracks/youtube/x.mp3"
				state.row = downloadableStemRow(t)
				state.row.ID = 701
				store.sizes[state.key] = state.size
				query = "?includeUrls=1&sourceRevision=" + strings.TrimPrefix(state.hash, "sha256:")
			case "same-digest-replacement-key":
				state.key = storage.NewDownloadSourceKey("wav")
			case "no-membership":
				state.owned = false
			case "other-account":
				user = uuid.New()
			case "other-private-owner":
				state.privateOwner = uuid.New()
			case "missing-publication":
				state.row.ID = 0
			case "wrong-worker-key":
				state.row.SourceStorageKey = storage.NewDownloadSourceKey("wav")
			case "wrong-generation":
				state.row.Generation++
			case "no-attempt":
				state.row.AttemptID = ""
			case "pending":
				state.row.Status = db.StemsStatusPending
			case "missing-source-object":
				delete(store.sizes, state.key)
			case "wrong-source-size":
				store.sizes[state.key]++
			case "missing-member-object":
				delete(store.sizes, members[len(members)-1].Key)
			case "wrong-member-size":
				store.sizes[members[len(members)-1].Key]++
			case "sign-error":
				store.signErrKey = members[len(members)-1].Key
				wantSigns = len(members) - 1
			case "commit-error":
				state.commitErr = errors.New("test commit failure")
				wantSigns = len(members)
			}
			rec := httptest.NewRecorder()
			router.ServeHTTP(rec, stemRevisionRequest(t, http.MethodGet, "/api/v1/tracks/42/stems"+query, "", user))
			requireStemRevisionRefusal(t, rec, tc.status, tc.code)
			if len(store.signed) != wantSigns {
				t.Fatalf("signed %d before refusal, want %d", len(store.signed), wantSigns)
			}
			events := store.events.snapshot()
			if tc.status == 400 && len(events) != 0 {
				t.Fatalf("invalid wire reached DB: %v", events)
			}
			switch tc.name {
			case "commit-error", "sign-error":
			case "missing-source-object", "wrong-source-size", "missing-member-object", "wrong-member-size":
				want := []string{"begin", "snapshot", "worker-row", "stat:" + state.key}
				if tc.code == "STEMS_MEMBER_UNAVAILABLE" {
					for _, m := range members {
						want = append(want, "stat:"+m.Key)
					}
				}
				want = append(want, "rollback")
				if !slices.Equal(events, want) {
					t.Fatalf("live-context conflict ordering: got %v want %v", events, want)
				}
			default:
				for _, e := range events {
					if strings.HasPrefix(e, "stat:") {
						t.Fatalf("refused before storage but got %s", e)
					}
				}
			}
		})
	}
}

func TestStemsPlaybackRevisionWithholdsEnteredResponsesOnTupleChange(t *testing.T) {
	for _, name := range []string{"source-replaced", "source-ABA", "membership-loss", "membership-ABA", "generation-change", "publication-ABA", "provenance-only-ABA"} {
		t.Run(name, func(t *testing.T) {
			state, store, router, members := stemRevisionFixture(t, false)
			store.entered, store.release = make(chan struct{}), make(chan struct{})
			revision := db.StoredPlaybackRevision(42, state.key, state.hash, state.size, uuid.Nil)
			query := "?includeUrls=1&sourceRevision=" + revision
			switch name {
			case "source-replaced", "provenance-only-ABA":
				store.holdEvent = "stat:" + state.key
			case "source-ABA":
				store.holdEvent = "stat:" + members[0].Key
			default:
				store.holdEvent = "sign:" + members[len(members)-1].Key
			}
			if name == "provenance-only-ABA" {
				query = "?sourceRevision=" + revision
			}
			rec := httptest.NewRecorder()
			req := stemRevisionRequest(t, http.MethodGet, "/api/v1/tracks/42/stems"+query, "", state.owner)
			done := make(chan struct{})
			go func() { defer close(done); router.ServeHTTP(rec, req) }()
			defer func() {
				select {
				case <-store.release:
				default:
					close(store.release)
				}
				<-done
			}()
			select {
			case <-store.entered:
			case <-done:
				t.Fatalf("did not enter held %s: %d %s", store.holdEvent, rec.Code, rec.Body.String())
			case <-time.After(3 * time.Second):
				t.Fatal("timed out entering real storage delegate")
			}
			if got := store.events.snapshot(); len(got) == 0 || got[len(got)-1] != store.holdEvent {
				t.Fatalf("fence did not follow entered delegate: %v", got)
			}
			// Actor changes the row versions, even when all logical values are
			// restored before the read resumes. Channels serialize the fixture.
			switch name {
			case "source-replaced":
				state.key = storage.NewDownloadSourceKey("wav")
				state.trackVersion++
			case "source-ABA", "provenance-only-ABA":
				key := state.key
				state.key = storage.NewDownloadSourceKey("wav")
				state.trackVersion++
				state.key = key
				state.trackVersion++
			case "membership-loss":
				state.owned = false
				state.membershipVersion++
			case "membership-ABA":
				state.owned = false
				state.membershipVersion++
				state.owned = true
				state.membershipVersion++
			case "generation-change":
				state.row.Generation++
				state.publicationVersion++
			case "publication-ABA":
				state.row.Generation++
				state.publicationVersion++
				state.row.Generation--
				state.publicationVersion++
			}
			close(store.release)
			<-done
			requireStemRevisionRefusal(t, rec, 409, "STEMS_PUBLICATION_CHANGED")
			if got := store.events.snapshot(); len(got) < 2 || !slices.Equal(got[len(got)-2:], []string{"lock", "rollback"}) {
				t.Fatalf("expected final lock to withdraw result: %v", got)
			}
			wantSigns := len(members)
			if name == "provenance-only-ABA" {
				wantSigns = 0
			}
			if len(store.signed) != wantSigns {
				t.Fatalf("did not exercise exact buffering: %v", store.signed)
			}
			if strings.HasSuffix(name, "ABA") {
				// An independent new request for current identical facts may use
				// them; the earlier response cannot inherit this authority.
				store.events.reset()
				store.signed, store.holdEvent = nil, ""
				rec = httptest.NewRecorder()
				router.ServeHTTP(rec, stemRevisionRequest(t, http.MethodGet, "/api/v1/tracks/42/stems"+query, "", state.owner))
				if rec.Code != 200 || decodeStemsBody(t, rec)["publicationSourceRevision"] != revision || len(store.signed) != wantSigns {
					t.Fatalf("fresh current publication failed: %d %s", rec.Code, rec.Body.String())
				}
			}
		})
	}
}
