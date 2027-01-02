package api

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/golang-jwt/jwt/v5"
	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/matcher"
	"github.com/openmusicplayer/backend/internal/storage"
)

type catalogObjects struct {
	data      map[string][]byte
	afterRead func()
}

func (o *catalogObjects) GetObject(_ context.Context, key string) (io.ReadCloser, *storage.ObjectInfo, error) {
	b, ok := o.data[key]
	if !ok {
		return nil, nil, io.EOF
	}
	if o.afterRead != nil {
		o.afterRead()
	}
	return io.NopCloser(bytes.NewReader(b)), &storage.ObjectInfo{Size: int64(len(b)), ContentType: "audio/mpeg"}, nil
}

type catalogFixture struct {
	t              *testing.T
	db             *db.DB
	repo           *db.CatalogRepository
	objects        *catalogObjects
	account, other uuid.UUID
	router         *Router
	key            []byte
}

func newCatalogFixture(t *testing.T, o CatalogOptions) *catalogFixture {
	t.Helper()
	database, _ := newPlaylistMixTestDB(t)
	f := &catalogFixture{t: t, db: database, repo: db.NewCatalogRepository(database), objects: &catalogObjects{data: make(map[string][]byte)}, key: []byte(uuid.NewString())}
	f.account = seedMixUser(t, database, "listener@example.test")
	f.other = seedMixUser(t, database, "other@example.test")
	service := auth.NewService(nil, nil, string(f.key))
	o.Repository = f.repo
	o.Objects = f.objects
	tracks := db.NewTrackRepository(database)
	f.router = NewRouterWithConfig(&RouterConfig{AuthHandlers: auth.NewHandlers(service), AuthService: service, Catalog: NewCatalogHandlers(o), LibraryHandlers: NewLibraryHandlers(tracks, db.NewLibraryRepository(database)), MatcherHandlers: matcher.NewHandler(nil, tracks), ResponseTransforms: true, CORSAllowedOrigins: []string{"https://fixture.invalid"}})
	return f
}
func (f *catalogFixture) request(user uuid.UUID, path string, body any, status int, out any) *httptest.ResponseRecorder {
	f.t.Helper()
	w := f.send(user, "catalog/"+path, body)
	if w.Code != status || w.Header().Get("Cache-Control") != "private, no-store" {
		f.t.Fatalf("%s: status=%d want %d; no-store=%q: %.200s", path, w.Code, status, w.Header().Get("Cache-Control"), w.Body.String())
	}
	if w.Header().Get("ETag") != "" {
		f.t.Fatal("private catalog response cached")
	}
	if out != nil {
		if err := json.Unmarshal(w.Body.Bytes(), out); err != nil {
			f.t.Fatalf("%s: %v", path, err)
		}
	}
	return w
}
func (f *catalogFixture) send(user uuid.UUID, path string, body any) *httptest.ResponseRecorder {
	method := "GET"
	if body != nil {
		method = "POST"
	}
	return f.do(method, user, path, body)
}
func (f *catalogFixture) put(user uuid.UUID, path, body string) *httptest.ResponseRecorder {
	return f.do("PUT", user, path, body)
}
func (f *catalogFixture) delete(user uuid.UUID, path string) *httptest.ResponseRecorder {
	return f.do("DELETE", user, path, nil)
}
func (f *catalogFixture) do(method string, user uuid.UUID, path string, body any) *httptest.ResponseRecorder {
	f.t.Helper()
	w := httptest.NewRecorder()
	f.router.ServeHTTP(w, f.signed(method, user, path, body))
	return w
}
func (f *catalogFixture) signed(method string, user uuid.UUID, path string, body any) *http.Request {
	f.t.Helper()
	var payload []byte
	if body != nil {
		if raw, ok := body.(string); ok {
			payload = []byte(raw)
		} else {
			var err error
			payload, err = json.Marshal(body)
			if err != nil {
				f.t.Fatal(err)
			}
		}
	}
	bearer, err := jwt.NewWithClaims(jwt.SigningMethodHS256, auth.Claims{UserID: user.String(), RegisteredClaims: jwt.RegisteredClaims{ExpiresAt: jwt.NewNumericDate(time.Now().Add(time.Minute))}}).SignedString(f.key)
	if err != nil {
		f.t.Fatal(err)
	}
	req := httptest.NewRequest(method, "/api/v1/"+path, bytes.NewReader(payload))
	req.Header.Set("Authorization", "Bearer "+bearer)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Origin", "https://fixture.invalid")
	if strings.Contains(path, "/stream?") {
		req.Header.Set("Accept-Encoding", "gzip")
	}
	return req
}
func (f *catalogFixture) importRows(from, sequence int64, records ...catalog.Record) {
	f.t.Helper()
	if _, err := f.repo.Import(context.Background(), bytes.NewReader(catalogtest.Feed(from, sequence, records...)), 0); err != nil {
		f.t.Fatal(err)
	}
}
func (f *catalogFixture) grant(row catalog.Record, canSave bool) catalog.Audio {
	f.t.Helper()
	b := catalogtest.Silence(row.DurationMS / 1000)
	key := storage.NewCatalogKey()
	f.objects.data[key] = b
	a := catalog.Audio{RecordingID: row.MBID, Key: key, SourceID: uuid.NewString(), SHA256: fmt.Sprintf("sha256:%x", sha256.Sum256(b)), Rate: 48000, Frames: 48 * row.DurationMS, Size: int64(len(b)), CanSave: canSave, Expires: time.Now().UTC().Add(time.Hour).Truncate(time.Second)}
	if _, _, err := f.repo.ReserveAudio(context.Background(), a, "synthetic silence"); err != nil {
		f.t.Fatal(err)
	}
	if err := f.repo.ActivateAudio(context.Background(), a, f.objects); err != nil {
		f.t.Fatal(err)
	}
	return a
}
func (f *catalogFixture) mustExec(stmt string, args ...any) {
	f.t.Helper()
	if _, err := f.db.Exec(stmt, args...); err != nil {
		f.t.Fatal(err)
	}
}
func (f *catalogFixture) count(stmt string, want int, args ...any) {
	f.t.Helper()
	var got int
	if err := f.db.QueryRow(`SELECT count(*) FROM `+stmt, args...).Scan(&got); err != nil || got != want {
		f.t.Fatalf("%s want %d, got %d: %v", stmt, want, got, err)
	}
}
func (f *catalogFixture) owned(row catalog.Record) int64 {
	f.t.Helper()
	var id int64
	if err := f.db.QueryRow(`INSERT INTO tracks(identity_hash,title,mb_recording_id,mb_verified,storage_key,duration_ms) VALUES($1,$2,$3,true,'original',$4) RETURNING id`, uuid.NewString(), row.Title, row.MBID, row.DurationMS).Scan(&id); err != nil {
		f.t.Fatal(err)
	}
	f.mustExec(`INSERT INTO user_library(user_id,track_id) VALUES($1,$2)`, f.account, id)
	return id
}
func (f *catalogFixture) playlist(ids ...int64) int64 {
	f.t.Helper()
	var id int64
	if err := f.db.QueryRow(`INSERT INTO playlists(user_id,name) VALUES($1,'Personal') RETURNING id`, f.account).Scan(&id); err != nil {
		f.t.Fatal(err)
	}
	for pos, track := range ids {
		f.mustExec(`INSERT INTO playlist_tracks(playlist_id,track_id,position) VALUES($1,$2,$3)`, id, track, pos)
	}
	return id
}
func catalogSong(artist, title string) catalog.Record {
	return catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: uuid.NewString(), ArtistMBIDs: []string{artist}, Artist: "Fixture Artist", Title: title, DurationMS: 36000}}
}
func TestCatalogDiscoverAndReject(t *testing.T) {
	song := catalogSong(uuid.NewString(), "Found once")
	song.SourceURLs = []string{"https://www.youtube.com/watch?v=ABCDEFGHIJK"}
	album := catalog.Record{Identity: catalog.Identity{Kind: catalog.Album, MBID: uuid.NewString(), Title: "Studio album", Artist: song.Artist, ReleaseDate: "2020-04-14"}}
	sourceCalls, offerCalls := 0, 0
	f := newCatalogFixture(t, CatalogOptions{Lookup: func(_ context.Context, r catalog.Record) ([]catalog.Source, bool) {
		sourceCalls++
		if r.MBID != song.MBID {
			t.Fatal("lookup did not get selected identity")
		}
		return []catalog.Source{{URL: "https://music.youtube.com/watch?v=ABCDEFGHIJK", Match: "linked"}, {URL: "https://soundcloud.com/fixture/another", Match: "candidate", UploadTitle: "Artist - Found once", Uploader: "Fixture", DurationMS: 35900}, {URL: "https://invalid.example"}, {URL: "https://music.youtube.com/watch?v=ABCDEFGHIJK", Match: "candidate", UploadTitle: "Found once (Official Audio)", DurationMS: 36000}}, true
	}, Offers: func(_ context.Context, artist, title string) ([]ReleaseOffer, bool, error) {
		offerCalls++
		if artist != album.Artist || title != album.Title {
			t.Fatal("leaked personal text to release adapter")
		}
		return []ReleaseOffer{{Title: title, Indexer: "fixture", SizeBytes: 42}}, false, nil
	}})
	user := f.account
	// Only a missing publication permits the legacy provider route. A transient
	// failure before the first page must not do so.
	for _, path := range []string{"search?q=found", "releases"} {
		response := f.request(user, path, nil, 404, nil)
		if !strings.Contains(response.Body.String(), "CATALOG_NOT_PUBLISHED") {
			t.Fatalf("missing publication: %s", response.Body.String())
		}
	}
	timeout := httptest.NewRecorder()
	catalogError(timeout, context.DeadlineExceeded)
	if timeout.Code != 503 || !strings.Contains(timeout.Body.String(), "CATALOG_UNAVAILABLE") {
		t.Fatal("a transient outage must not look like an absent publication")
	}
	f.importRows(0, 3, song, album)
	var p catalog.Page
	f.request(user, "search?q=found+on", nil, 200, &p)
	if len(p.Results) != 1 || p.Results[0].MBID != song.MBID || p.Results[0].TrackID != 0 || p.Results[0].SourceID != "" || !p.OffersEnabled {
		t.Fatal(p)
	}
	f.request(user, "releases", nil, 200, &p)
	if len(p.Results) != 1 || p.Results[0].MBID != album.MBID {
		t.Fatal(p)
	}
	path := "recordings/" + song.MBID + "/"
	var sources catalog.Sources
	f.request(user, path+"sources", nil, 200, &sources)
	if sourceCalls+offerCalls != 0 || len(sources.Sources) != 1 || sources.Sources[0].Match != "linked" {
		t.Fatal(sources)
	}
	f.request(user, path+"sources?lookup=providers", nil, 200, &sources)
	if sourceCalls != 1 || offerCalls != 0 || len(sources.Sources) != 2 || sources.Sources[1].Provider != "soundcloud" || sources.Sources[1].Uploader != "Fixture" || sources.Sources[0].UploadTitle != "Found once (Official Audio)" || sources.Sources[0].Match != "linked" || !sources.Partial {
		t.Fatal(sources)
	}
	id := sources.Sources[1].SourceID
	f.request(user, path+"stream?sourceId="+id, nil, 404, nil)
	f.request(user, path+"save", map[string]string{"sourceId": id}, 404, nil)
	reject := map[string]string{"sourceId": id}
	f.request(f.other, path+"reject", reject, 409, nil)
	f.request(user, path+"reject", reject, 200, nil)
	f.request(user, path+"reject", reject, 200, nil)
	f.request(user, path+"sources?lookup=providers", nil, 200, &sources)
	if len(sources.Sources) != 1 {
		t.Fatal("rejected source returned", sources)
	}
	f.request(f.other, path+"sources?lookup=providers", nil, 200, &sources)
	if len(sources.Sources) != 2 {
		t.Fatal("other account affected", sources)
	}
	f.request(user, "release-groups/"+album.MBID+"/offers?q=private", nil, 400, nil)
	f.request(user, "release-groups/"+album.MBID+"/offers", nil, 200, nil)
	if offerCalls != 1 || sourceCalls != 3 {
		t.Fatal("unexpected provider traffic", offerCalls, sourceCalls)
	}
	for _, p := range []string{"search?q=a&q=b", "search?q=%FF", "search?kind=song", "search?q=a&offset=-1", "search?q=a&limit=51", path + "sources?lookup=both", path + "stream?sourceId=wrong", "recordings/" + strings.ToUpper(song.MBID) + "/sources"} {
		f.request(user, p, nil, 400, nil)
	}
	for _, body := range []string{`{"trackId":1,"trackId":2,"playlistId":3}`, `{"trackId":3,"playlistId":0}`, `{"SourceId":"wrong"}`, `{"sourceId":"` + id + `","playlistId":null}`, `{"trackId":2,"playlistId":3,"userId":"x"}`, `{"sourceId":"` + id + `"}{}`} {
		f.request(user, path+"save", body, 400, nil)
	}
	f.count("catalog_source_rejections", 1)
	f.count("tracks", 0)
	f.count("user_library", 0)
	f.count("download_jobs", 0)
}

func TestCatalogRadioPlaylistAndSave(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	ctx := context.Background()
	user := f.account
	artist := uuid.NewString()
	seed := catalogSong(artist, "Existing")
	next := catalogSong(artist, "Next")
	other := catalogSong(uuid.NewString(), "Across artists")
	owned := catalogSong(artist, "Saved earlier")
	muted := catalogSong(artist, "Thumbs down")
	noSound := catalogSong(artist, "No grant")
	seed.RelatedMBIDs = []string{other.MBID}
	f.importRows(0, 9, seed, next, other, owned, muted, noSound)
	seedID := f.owned(seed)
	ownedID := f.owned(owned)
	p := f.playlist(seedID)
	a, b := f.grant(next, true), f.grant(other, false)
	f.grant(muted, true)
	f.mustExec(`INSERT INTO weekly_profiles(user_id,state) VALUES($1,$2)`, user, `{"Feedback":{"`+muted.MBID+`":{"vote":"down"}}}`)
	radio := catalog.Recommendation{Mode: "radio", SeedTrackIDs: []int64{seedID}}
	var page catalog.Page
	f.request(user, "recommendations", radio, 200, &page)
	if len(page.Results) != 2 || page.Results[0].MBID != other.MBID || page.Results[1].MBID != next.MBID {
		t.Fatal("bad radio picks", page)
	}
	for _, entry := range page.Results {
		if entry.TrackID != 0 || entry.Reason == "" {
			t.Fatal(entry)
		}
		path := "recordings/" + entry.MBID + "/stream?sourceId=" + entry.SourceID
		w := f.request(user, path, nil, 200, nil)
		h := w.Header()
		if h.Get("X-SoundQ-Preview-Length") != "full" || h.Get("X-SoundQ-Recording-Id") != entry.MBID || h.Get("X-SoundQ-Source-Id") != entry.SourceID || h.Get("X-SoundQ-Preview-Sample-Rate") != "48000" || h.Get("X-SoundQ-Preview-Frames") != "1728000" || h.Get("Content-Encoding") != "" || !strings.Contains(strings.Join(h.Values("Access-Control-Expose-Headers"), ","), "X-SoundQ-Source-Id") || h.Get("Content-Length") != fmt.Sprint(w.Body.Len()) || !bytes.Equal(w.Body.Bytes(), catalogtest.Silence(36)) {
			t.Fatalf("bad stream envelope: %v", h)
		}
	}
	f.request(user, "recordings/"+other.MBID+"/save", catalog.Save{SourceID: b.SourceID}, 404, nil)
	radio.ExcludeMBIDs = []string{other.MBID}
	f.request(user, "recommendations", radio, 200, &page)
	if len(page.Results) != 1 || page.Results[0].MBID != next.MBID {
		t.Fatal(page)
	}
	f.request(f.other, "recommendations", radio, 404, nil)
	playlist := catalog.Recommendation{Mode: "playlist", PlaylistID: p}
	f.request(user, "recommendations", playlist, 200, &page)
	if len(page.Results) != 2 {
		t.Fatal(page)
	}
	for _, row := range page.Results {
		if row.MBID != owned.MBID && row.MBID != next.MBID {
			t.Fatal(row)
		}
	}
	f.request(f.other, "recommendations", playlist, 404, nil)
	f.count("tracks", 2)
	f.count("user_library", 2)
	f.count("playlist_tracks", 1)
	f.count("download_jobs", 0)
	f.count("play_events", 0)
	save := "recordings/" + next.MBID + "/save"
	choice := catalog.Save{SourceID: a.SourceID, PlaylistID: p}
	f.request(f.other, save, choice, 404, nil)
	f.count("tracks", 2)
	f.count("user_library", 2)
	f.mustExec(`UPDATE playlists SET is_public=true WHERE id=$1`, p)
	f.request(user, save, choice, 404, nil)
	f.count("tracks", 2)
	f.mustExec(`UPDATE playlists SET is_public=false WHERE id=$1`, p)
	var receipt catalog.Receipt
	f.request(user, save, choice, 200, &receipt)
	if !receipt.Added || !receipt.Saved || receipt.TrackID <= 0 || receipt.PlaylistID != p || receipt.MBID != next.MBID {
		t.Fatal(receipt)
	}
	id := receipt.TrackID
	f.request(user, save, choice, 200, &receipt)
	if receipt.Added || receipt.Saved || receipt.TrackID != id {
		t.Fatal("non-idempotent Keep", receipt)
	}
	f.request(user, "recordings/"+owned.MBID+"/save", catalog.Save{TrackID: ownedID, PlaylistID: p}, 200, &receipt)
	if !receipt.Added || receipt.Saved {
		t.Fatal(receipt)
	}
	f.request(user, "recommendations", playlist, 200, &page)
	if len(page.Results) != 0 {
		t.Fatal("recommending duplicates", page)
	}
	f.request(user, "recommendations", radio, 200, &page)
	if len(page.Results) != 0 {
		t.Fatal("saved music returned as unsaved", page)
	}
	f.count("playlist_tracks WHERE playlist_id=$1 AND position=1 AND track_id=$2", 1, p, id)
	f.count("user_library WHERE user_id=$1 AND track_id=$2", 1, user, id)
	f.count("tracks WHERE id=$1 AND storage_key=$2 AND source_file_hash=$3 AND mb_recording_id=$4", 1, id, a.Key, a.SHA256, next.MBID)
	f.request(f.other, save, catalog.Save{SourceID: a.SourceID}, 200, &receipt)
	if !receipt.Saved || receipt.TrackID != id {
		t.Fatal(receipt)
	}
	f.count("tracks", 3)
	f.count("user_library", 4)
	f.count("playlist_tracks", 3)
	if err := f.repo.Revoke(ctx, other.MBID, b.SourceID); err != nil {
		t.Fatal(err)
	}
	f.request(user, "recordings/"+other.MBID+"/stream?sourceId="+b.SourceID, nil, 404, nil)
	tombstone := catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: next.MBID}, Deleted: true}
	f.importRows(9, 10, tombstone)
	f.importRows(10, 11, next)
	f.request(user, "recordings/"+next.MBID+"/stream?sourceId="+a.SourceID, nil, 404, nil)
	f.count("tracks", 3)
	f.count("user_library", 4)
	f.count("playlist_tracks", 3)
	f.count("download_jobs", 0)
}
