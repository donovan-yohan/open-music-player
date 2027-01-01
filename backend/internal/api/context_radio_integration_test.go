package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/radio"
	"github.com/openmusicplayer/backend/internal/storage"
	"github.com/openmusicplayer/backend/internal/taste"
)

type contextChoice struct {
	Track     *TrackResponse `json:"track"`
	Recording *catalog.Entry `json:"recording"`
	Reason    string         `json:"reason"`
	BPM       float64        `json:"bpm"`
}

func contextRadio(t *testing.T, f *catalogFixture, objects radioObjectReader) func(uuid.UUID, string) []contextChoice {
	t.Helper()
	s := newRadioWireServer(t, NewRadioHandlers(db.NewLibraryRepository(f.db), objects), nil)
	return func(owner uuid.UUID, body string) []contextChoice {
		t.Helper()
		status, header, raw := radioWirePost(t, s, radioRecommendationsPath, signNearbyTestToken(t, owner, radioFixtureSecret), body)
		var out struct {
			Version string          `json:"algorithmVersion"`
			Rows    []contextChoice `json:"recommendations"`
		}
		if status != 200 || header.Get("Cache-Control") != "private, no-store" || json.Unmarshal([]byte(raw), &out) != nil || out.Version != "context-radio-v3" || out.Rows == nil {
			t.Fatalf("context response: %d %s", status, raw)
		}
		for _, field := range []string{"storageKey", "preference", "weight", "sourceUrls", "playCount"} {
			if strings.Contains(raw, field) {
				t.Fatalf("internal %s in recommendation", field)
			}
		}
		for _, row := range out.Rows {
			if (row.Track == nil) == (row.Recording == nil) || row.Reason == "" {
				t.Fatalf("ambiguous choice: %s", raw)
			}
			if r := row.Recording; r != nil && (r.TrackID != 0 || !catalog.ValidID(r.SourceID) || !catalog.ValidID(r.MBID) || r.Kind != catalog.Song) {
				t.Fatalf("invalid unsaved recording: %s", raw)
			}
		}
		return out.Rows
	}
}

func TestContextRadioPlaylistThenProfileWithoutCatalog(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	seed := newRadioSeed(t, f.db, t.Context())
	var ids []int64
	for i := range 12 {
		artist := fmt.Sprintf("Other %d", i)
		if i == 0 {
			artist = "The Quartet"
		}
		ids = append(ids, seed(f.account, fmt.Sprint(i), artist, "radio/p", 180000, 0))
	}
	p := f.playlist(ids...)
	liked := seed(f.account, "A favorite", "Metal", "radio/m", 180000, 0)
	match := seed(f.account, "Opening night", "The Quartet", "radio/j", 180000, 0)
	_ = seed(f.account, "No evidence", "Other", "radio/o", 180000, 0)
	profileOf(t, f, f.account, `{"revision":"none","songs":[{"artist":"Metal","title":"A favorite","weight":100}]}`)
	read := contextRadio(t, f, radioPresentAudio{})
	body := fmt.Sprintf(`{"context":"playlist","playlistId":%d,"mode":"playlist","sources":"all"}`, p)
	check := func(who uuid.UUID, query string, expected ...int64) {
		t.Helper()
		var got []int64
		for _, row := range read(who, query) {
			got = append(got, row.Track.ID)
		}
		if !slices.Equal(got, expected) {
			t.Fatalf("got %v, want %v", got, expected)
		}
	}
	check(f.account, body, match, liked)
	server := newRadioWireServer(t, NewRadioHandlers(db.NewLibraryRepository(f.db), radioPresentAudio{}), nil)
	catalogOnly := strings.Replace(body, `"all"`, `"catalog"`, 1)
	status, header, raw := radioWirePost(t, server, radioRecommendationsPath, signNearbyTestToken(t, f.account, radioFixtureSecret), catalogOnly)
	var missing struct {
		Code string `json:"code"`
	}
	if status != 404 || header.Get("Cache-Control") != "private, no-store" || json.Unmarshal([]byte(raw), &missing) != nil || missing.Code != "CATALOG_NOT_PUBLISHED" {
		t.Fatalf("catalog-only request must distinguish unpublished from exhausted: %d %s", status, raw)
	}
	check(f.account, strings.Replace(body, `"all"`, `"library"`, 1), match, liked)
	check(f.account, strings.Replace(body, `"mode":"playlist"`, `"mode":"mix"`, 1))
	check(f.account, fmt.Sprintf(`{"context":"song","mode":"playlist","sources":"all","seedTrackIds":[%d],"excludeTrackIds":[%d]}`, ids[0], match), liked)
	check(f.other, body)
	// With no playlist context, both distinct Quartet saves now provide
	// independent artist evidence, behind the stronger reviewed favorite.
	check(f.account, fmt.Sprintf(`{"context":"playlist","playlistId":%d,"mode":"playlist","sources":"all"}`, f.playlist()), liked, ids[0], match)
	f.count("playlist_tracks WHERE playlist_id=$1", len(ids), p)
	f.count("play_events", 0)
}

func TestContextRadioSamplesOnlyCurrentPlaylistMembers(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	seed := newRadioSeed(t, f.db, t.Context())
	kept := seed(f.account, "Opening", "Ensemble", "radio/kept", 180000, 0)
	gone := seed(f.account, "Removed", "Other band", "radio/gone", 180000, 0)
	playlist := f.playlist(kept, gone)
	match := seed(f.account, "Second movement", "Ensemble", "radio/match", 180000, 0)
	seed(f.account, "Wrong album", "Other band", "radio/other", 180000, 0)
	if err := db.NewLibraryRepository(f.db).RemoveTrackFromLibrary(t.Context(), f.account, gone); err != nil {
		t.Fatal(err)
	}
	f.count("playlist_tracks WHERE playlist_id=$1", 2, playlist)
	get := contextRadio(t, f, radioPresentAudio{})
	got := get(f.account, fmt.Sprintf(`{"context":"playlist","playlistId":%d,"mode":"playlist","sources":"library"}`, playlist))
	if len(got) != 1 || got[0].Track == nil || got[0].Track.ID != match {
		t.Fatalf("removed member changed playlist recommendations: %+v", got)
	}
	if got := get(f.account, fmt.Sprintf(`{"context":"song","seedTrackIds":[%d,%d],"mode":"playlist","sources":"library"}`, kept, gone)); len(got) != 0 {
		t.Fatalf("explicit inaccessible seed was silently dropped: %+v", got)
	}
}

func TestContextRadioPlaylistUsesArtistsOutsideTheAnalysisSample(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	seed := newRadioSeed(t, f.db, t.Context())
	var ids []int64
	for i := range 12 {
		artist := fmt.Sprintf("Other %d", i)
		if i == 3 || i == 6 {
			artist = "Ensemble"
		}
		ids = append(ids, seed(f.account, fmt.Sprint(i), artist, "radio/p", 180000, 0))
	}
	p := f.playlist(ids...)
	liked := seed(f.account, "A favorite", "Artist D", "radio/a", 180000, 0)
	match := seed(f.account, "Next volume", "Ensemble", "radio/b", 180000, 0)
	profileOf(t, f, f.account, `{"revision":"none","songs":[{"artist":"Artist D","title":"A favorite","weight":100}]}`)
	read := contextRadio(t, f, radioPresentAudio{})
	body := fmt.Sprintf(`{"context":"playlist","playlistId":%d,"mode":"playlist","sources":"all"}`, p)
	rows := read(f.account, body)
	if len(rows) != 2 || rows[0].Track.ID != match || rows[0].Reason != "same_artist" || rows[1].Track.ID != liked {
		t.Fatalf("playlist's recurring artist should lead the personal fallback: %+v", rows)
	}
}

func TestContextRadioLibraryAndMixShareListeningEvidence(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	seed := newRadioSeed(t, f.db, t.Context())
	a := seed(f.account, "Anchor", "Band", "radio/anchor", 240000, 120)
	plain := seed(f.account, "Control", "A", "radio/plain", 180000, 120)
	liked := seed(f.account, "Also by B", "B", "radio/b", 180000, 120)
	played := seed(f.account, "Remember", "B", "radio/played", 180000, 84)
	f.mustExec(`INSERT INTO play_events(user_id,track_id,skipped) SELECT $1,$2,false FROM generate_series(1,6)`, f.account, played)
	read := contextRadio(t, f, radioPresentAudio{})
	for _, mode := range []string{"playlist", "mix"} {
		body := fmt.Sprintf(`{"context":"library","seedTrackIds":[%d],"excludeTrackIds":[%d],"mode":%q,"sources":"all"}`, a, played, mode)
		rows := read(f.account, body)
		if len(rows) != 2 || rows[0].Track.ID != liked || rows[1].Track.ID != plain || (rows[0].BPM == 120) != (mode == "mix") {
			t.Fatalf("%s ignored artist history: %+v", mode, rows)
		}
	}
}

func TestContextRadioOffsetAdvancesBeforeStorageWithoutExpandingProbes(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	seed := newRadioSeed(t, f.db, t.Context())
	first := seed(f.account, "First", "Same artist", "radio/anchor", 180000, 120)
	last := int64(0)
	for i := 0; i < 70; i++ {
		last = seed(f.account, fmt.Sprintf("Song %d", i), "Same artist", fmt.Sprintf("radio/song-%d", i), 180000, 120)
	}
	var probes atomic.Int32
	read := contextRadio(t, f, starterProbe(func(key string) (*storage.ObjectInfo, error) {
		probes.Add(1)
		return &storage.ObjectInfo{Size: 4096}, nil
	}))
	get := func(offset int) []contextChoice {
		probes.Store(0)
		rows := read(f.account, fmt.Sprintf(`{"context":"song","seedTrackIds":[%d],"mode":"playlist","sources":"library","offset":%d}`, first, offset))
		if probes.Load() > radio.ProbeLimit {
			t.Fatalf("offset %d caused %d storage probes", offset, probes.Load())
		}
		return rows
	}
	if rows := get(0); len(rows) != 5 || rows[0].Track.ID == last {
		t.Fatalf("unexpected first window: %+v", rows)
	}
	if rows := get(69); len(rows) != 1 || rows[0].Track.ID != last || probes.Load() != 1 {
		t.Fatalf("wrong tail after advancing past the probe budget: %+v, probes=%d", rows, probes.Load())
	}
	for _, offset := range []int{70, 2 * radio.CandidateLimit} {
		if rows := get(offset); len(rows) != 0 || probes.Load() != 0 {
			t.Fatalf("offset %d should terminate without another probe", offset)
		}
	}
}

func TestContextRadioOrdersGrantedRecordingsAndOwnedTracks(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	artist := uuid.NewString()
	anchor, unsaved, metadata := catalogSong(artist, "Seed"), catalogSong(artist, "Playable only"), catalogSong(artist, "No grant")
	anchor.RelatedMBIDs = []string{unsaved.MBID, metadata.MBID}
	f.importRows(0, 1, anchor, unsaved, metadata)
	a := f.owned(anchor)
	p := f.playlist(a)
	grant := f.grant(unsaved, false)
	seed := newRadioSeed(t, f.db, t.Context())
	other := seed(f.account, "Also saved", anchor.Artist, "radio/other", 180000, 0)
	f.mustExec(`UPDATE tracks SET artist=$1 WHERE id=$2`, anchor.Artist, a)
	var revoke atomic.Bool
	read := contextRadio(t, f, starterProbe(func(key string) (*storage.ObjectInfo, error) {
		if key == grant.Key {
			if revoke.Load() {
				if err := f.repo.Revoke(context.Background(), unsaved.MBID, grant.SourceID); err != nil {
					return nil, err
				}
			}
			return &storage.ObjectInfo{Size: grant.Size}, nil
		}
		return &storage.ObjectInfo{Size: 4096}, nil
	}))
	body := fmt.Sprintf(`{"context":"playlist","playlistId":%d,"mode":"playlist","sources":"all"}`, p)
	rows := read(f.account, body)
	if len(rows) != 2 || rows[0].Recording == nil || rows[0].Recording.SourceID != grant.SourceID || rows[0].Recording.CanSave || rows[1].Track.ID != other {
		t.Fatalf("should prefer directly related, approved recording without saving: %+v", rows)
	}
	if tail := read(f.account, strings.TrimSuffix(body, "}")+`,"offset":1}`); len(tail) != 1 || tail[0].Track.ID != other {
		t.Fatalf("mixed page did not advance past the granted recording: %+v", tail)
	}
	for _, filtered := range []string{strings.Replace(body, `"all"`, `"library"`, 1), fmt.Sprintf(`%s,"excludeMbids":[%q]}`, body[:len(body)-1], unsaved.MBID)} {
		if got := read(f.account, filtered); len(got) != 1 || got[0].Track.ID != other {
			t.Fatalf("ignored availability filter: %+v", got)
		}
	}
	revoke.Store(true)
	if got := read(f.account, body); len(got) != 1 || got[0].Track.ID != other {
		t.Fatalf("revocation during probe must withdraw only the exact recording: %+v", got)
	}
	f.count("user_library WHERE user_id=$1", 2, f.account)
	f.count("playlist_tracks WHERE playlist_id=$1", 1, p)
	f.count("play_events", 0)
}

func TestContextRadioRejectsStaleOrUnavailableSourceWithoutLosingTheLibrary(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	identity := uuid.NewString()
	start, track, denied := catalogSong(identity, "Current"), catalogSong(identity, "On file"), catalogSong(identity, "Elsewhere")
	f.importRows(0, 1, start, track, denied)
	id := f.owned(track)
	g := f.grant(denied, true)
	body := fmt.Sprintf(`{"context":"song","seedMbid":%q,"mode":"playlist","sources":"all","variation":164}`, start.MBID)
	for _, bad := range []string{"mismatched", "unavailable"} {
		read := contextRadio(t, f, starterProbe(func(key string) (*storage.ObjectInfo, error) {
			if key == g.Key {
				if bad == "unavailable" {
					return nil, errors.New("test copy not accessible")
				}
				return &storage.ObjectInfo{Size: g.Size - 1}, nil
			}
			return &storage.ObjectInfo{Size: 4096}, nil
		}))
		got := read(f.account, body)
		if len(got) != 1 || got[0].Track == nil || got[0].Track.ID != id {
			t.Fatalf("%s copy displaced the owned fallback: %+v", bad, got)
		}
	}
	read := contextRadio(t, f, starterProbe(func(string) (*storage.ObjectInfo, error) { return &storage.ObjectInfo{Size: g.Size}, nil }))
	if err := f.repo.Reject(t.Context(), f.account, denied.MBID, g.SourceID, "wrong recording"); err != nil {
		t.Fatal(err)
	}
	catalogOnly := strings.Replace(body, `"all"`, `"catalog"`, 1)
	if got := read(f.account, catalogOnly); len(got) != 0 {
		t.Fatal("rejected copy reappeared")
	}
	if got := read(f.other, catalogOnly); len(got) != 1 || got[0].Recording == nil || got[0].Recording.SourceID != g.SourceID || !got[0].Recording.CanSave {
		t.Fatal("cross-account suppression or missing capability")
	}
	f.count("user_library WHERE user_id=$1", 0, f.other)
	f.count("play_events", 0)
}

func TestContextRadioLibraryWithoutSeedUsesReviewedPreferences(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	seed := newRadioSeed(t, f.db, t.Context())
	plain := seed(f.account, "Different", "D", "radio/a", 180000, 118)
	fav := seed(f.account, "Different album", "Artist P", "radio/b", 180000, 87)
	foreign := seed(f.other, "Private", "Artist P", "radio/f", 180000, 87)
	profileOf(t, f, f.account, `{"revision":"none","songs":[{"artist":"Artist P","title":"On another service","weight":100}]}`)
	read := contextRadio(t, f, radioPresentAudio{})
	body := `{"context":"library","mode":"playlist","sources":"all"}`
	rows := read(f.account, body)
	if len(rows) != 2 || rows[0].Track.ID != fav || rows[1].Track.ID != plain {
		t.Fatal("did not use the account preference before a cold library fallback")
	}
	if got := read(f.account, fmt.Sprintf(`%s,"seedTrackIds":[%d]}`, body[:len(body)-1], foreign)); len(got) != 0 {
		t.Fatal("inaccessible seed fell back to personal shuffle")
	}
	if got := read(f.account, strings.Replace(body, `"playlist"`, `"mix"`, 1)); len(got) != 0 {
		t.Fatal("unanchored Mix claimed a transition")
	}
	f.count("tracks", 3)
	f.count("play_events", 0)
}

func TestContextRadioShortlistKeepsTheContextAndAllTasteSources(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	seed := newRadioSeed(t, f.db, t.Context())
	add := func(artist string) int64 { return seed(f.account, "New cut", artist, "radio/local", 180000, 0) }
	anchor := add("Quartet")
	list := f.playlist(anchor)
	match := add("Quartet")
	genre := add("Another ensemble")
	f.mustExec(`UPDATE tracks SET genre='Jazz' WHERE id IN ($1,$2)`, anchor, genre)
	favorite, youtube, spotify := add("Live"), add("North"), add("West")
	listened := seed(f.account, "Other cut", "Live", "radio/heard", 180000, 0)
	f.mustExec(`INSERT INTO play_events(user_id,track_id) SELECT $1,$2 FROM generate_series(1,6)`, f.account, listened)
	yt := importsOf(t, f, f.account, replaceImport("none", "youtube", taste.Song{Artist: "North", Title: "Past", Weight: 95}))
	sp := importsOf(t, f, f.account, replaceImport(yt.Revision, "spotify", taste.Song{Artist: "West", Title: "Before", Weight: 40}))
	// These are playable, but have no evidence. A recency-only limit would
	// discard all five relevant tracks before ranking them.
	f.mustExec(`WITH added AS (
		INSERT INTO tracks(identity_hash,title,artist,storage_key,duration_ms)
		SELECT 'window-'||i,'Filler','Artist '||i,'radio/other',180000 FROM generate_series(1,300) AS i RETURNING id)
		INSERT INTO user_library(user_id,track_id) SELECT $1,id FROM added`, f.account)
	get := contextRadio(t, f, radioPresentAudio{})
	check := func(scope string, want ...int64) {
		t.Helper()
		for _, variation := range []int{0, 49} {
			// The anchor itself would also earn credit from playlist membership.
			limit := 10
			if scope == `"context":"library"` {
				limit = len(want) // the rest of the Library is eligible after the profile
			}
			body := fmt.Sprintf(`{%s,"excludeTrackIds":[%d,%d],"mode":"playlist","sources":"all","variation":%d,"limit":%d}`, scope, listened, anchor, variation, limit)
			rows := get(f.account, body)
			got := make([]int64, 0, len(rows))
			for _, row := range rows {
				got = append(got, row.Track.ID)
			}
			if len(got) != len(want) || (want[0] == match && (got[0] != match || got[1] != genre)) {
				t.Fatalf("%s: got %v, wanted context before personal results %v", scope, got, want)
			}
			for _, id := range want {
				if !slices.Contains(got, id) {
					t.Fatalf("%s: missing %d in %v", scope, id, got)
				}
			}
		}
	}
	playlist := fmt.Sprintf(`"context":"playlist","playlistId":%d`, list)
	check(playlist, match, genre, youtube, favorite, spotify)
	check(fmt.Sprintf(`"context":"song","seedTrackIds":[%d]`, anchor), match, genre, youtube, favorite, spotify)
	check(`"context":"library"`, youtube, favorite, spotify)
	noSpotify := importsOf(t, f, f.account, removeImport(sp.Revision, "spotify"))
	check(playlist, match, genre, youtube, favorite)
	importsOf(t, f, f.account, removeImport(noSpotify.Revision, "youtube"))
	check(playlist, match, genre, favorite)
	// Placeholder labels on untagged files must not crowd out actual preferences.
	f.mustExec(`UPDATE tracks SET artist='Various Artists', genre='Other' WHERE storage_key='radio/other' OR id=$1`, anchor)
	check(playlist, favorite)
	check(fmt.Sprintf(`"context":"song","seedTrackIds":[%d]`, anchor), favorite)
	f.count("play_events", 6)
	f.count("playlist_tracks", 1)
}

func TestContextRadioNeverRecommendsAnotherCopyOfTheSeed(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	song := catalogSong(uuid.NewString(), "Original")
	a, b := f.owned(song), f.owned(song)
	f.mustExec(`UPDATE tracks SET artist=$1 WHERE id IN ($2,$3)`, song.Artist, a, b)
	other := newRadioSeed(t, f.db, t.Context())(f.account, "Another track", song.Artist, "radio/other", 180000, 0)
	get := contextRadio(t, f, radioPresentAudio{})
	for _, scope := range []string{"library", "song"} {
		rows := get(f.account, fmt.Sprintf(`{"context":%q,"mode":"playlist","sources":"all","seedTrackIds":[%d]}`, scope, a))
		if len(rows) != 1 || rows[0].Track.ID != other {
			t.Fatalf("%s radio repeated the selected recording without a catalog: %+v", scope, rows)
		}
	}
}

func TestContextRadioRefreshReachesAnOlderWindow(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	seed := newRadioSeed(t, f.db, t.Context())
	old := seed(f.account, "First", "Artist", "radio/a", 180000, 0)
	profileOf(t, f, f.account, `{"revision":"none","songs":[{"artist":"Artist","title":"First","weight":95}]}`)
	f.mustExec(`WITH added AS (
		INSERT INTO tracks(identity_hash,title,artist,storage_key,duration_ms)
		SELECT 'window-'||i,'Filler','Band '||i,'radio/other',180000 FROM generate_series(1,1200) AS i RETURNING id)
		INSERT INTO user_library(user_id,track_id) SELECT $1,id FROM added`, f.account)
	get := contextRadio(t, f, radioPresentAudio{})
	for _, variation := range []int{400, 730} {
		rows := get(f.account, fmt.Sprintf(`{"context":"library","mode":"playlist","sources":"library","variation":%d}`, variation))
		if len(rows) != 5 || rows[0].Track.ID != old {
			t.Fatalf("variation %d never found the oldest favorite: %+v", variation, rows)
		}
	}
}

func (f *catalogFixture) grantCrowdedRadioWindow(match catalog.Record, metadata ...catalog.Record) {
	f.t.Helper()
	rows := []catalog.Record{match}
	for i := range radio.CandidateLimit {
		other := catalogSong(uuid.NewString(), fmt.Sprintf("Popular %d", i))
		other.Artist, other.DurationMS, other.Weight = "Other artist", 2000, 50
		rows = append(rows, other)
	}
	f.importRows(0, 1, append(rows, metadata...)...)
	for _, rec := range rows {
		f.grant(rec, false)
	}
}

func TestContextRadioAlbumSurvivesMissingArtistIDs(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	seed := catalogSong(uuid.NewString(), "Overture")
	seed.ArtistMBIDs, seed.AlbumMBID = nil, uuid.NewString()
	match := catalogSong(uuid.NewString(), "Interlude")
	match.Artist, match.AlbumMBID = "Guest", seed.AlbumMBID
	f.grantCrowdedRadioWindow(match, seed)
	get := contextRadio(t, f, starterProbe(func(key string) (*storage.ObjectInfo, error) {
		return &storage.ObjectInfo{Size: int64(len(f.objects.data[key]))}, nil
	}))
	got := get(f.account, fmt.Sprintf(`{"context":"playlist","playlistId":%d,"mode":"playlist","sources":"catalog"}`, f.playlist(f.owned(seed))))
	if len(got) != 1 || got[0].Recording == nil || got[0].Recording.MBID != match.MBID {
		t.Fatalf("album missing from granted recordings without artist IDs: %+v", got)
	}
}

func TestContextRadioArtistCreditAtCatalogCutoff(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	const credit = "Café group"
	seed := newRadioSeed(t, f.db, t.Context())(f.account, "Seed", credit, "owned/seed", 180000, 0)
	// Keep the selection outside listening taste: only context can score.
	f.mustExec(`WITH added AS (
		INSERT INTO tracks(identity_hash,title,artist,storage_key,duration_ms)
		SELECT 'solo-'||i,'Solo','Other '||i,'owned/solo',180000 FROM generate_series(1,512) i RETURNING id)
		INSERT INTO user_library(user_id,track_id) SELECT $1,id FROM added`, f.account)
	artist := uuid.NewString()
	exact := catalogSong(artist, "Exact")
	exact.Artist, exact.Weight = credit, 1
	rows := []catalog.Record{exact}
	for i := range radio.CandidateLimit {
		song := catalogSong(artist, fmt.Sprintf("Variant %d", i))
		song.Artist, song.Weight = "CAFE\u0301  \u00a0Group", 50
		rows = append(rows, song)
	}
	f.importRows(0, 1, rows...)
	grants := map[string]string{}
	for _, song := range rows {
		grants[song.MBID] = f.grant(song, false).SourceID
	}
	req, err := radio.NewContextRequest([]int64{seed}, nil, 1, radio.Playlist, radio.Context{Kind: "song", Sources: "catalog"})
	if err != nil {
		t.Fatal(err)
	}
	_, pool, err := db.NewLibraryRepository(f.db).RadioCandidates(t.Context(), f.account, req)
	if err != nil || len(pool) != radio.CandidateLimit {
		t.Fatalf("catalog window: %d, %v", len(pool), err)
	}
	for _, c := range pool {
		if c.Recording == nil || c.Recording.MBID == exact.MBID || c.Features.Preference != 0 || c.Features.LibraryMatch {
			t.Fatal("expected only variants with no personal fallback")
		}
	}
	get := contextRadio(t, f, starterProbe(func(key string) (*storage.ObjectInfo, error) {
		return &storage.ObjectInfo{Size: int64(len(f.objects.data[key]))}, nil
	}))
	got := get(f.account, fmt.Sprintf(`{"context":"song","seedTrackIds":[%d],"mode":"playlist","sources":"catalog","limit":1}`, seed))
	if len(got) != 1 || got[0].Recording == nil || got[0].Recording.MBID == exact.MBID || grants[got[0].Recording.MBID] != got[0].Recording.SourceID || got[0].Reason != "same_artist" {
		t.Fatalf("expected granted same-artist variant after cutoff, got %+v", got)
	}
}

func TestContextRadioVerifiedCollaborationsAtCatalogCutoff(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	a, b := uuid.NewString(), uuid.NewString()
	seed := newRadioSeed(t, f.db, t.Context())(f.account, "Seed", "Solo", "owned/seed", 180000, 0)
	f.mustExec(`UPDATE tracks SET mb_verified=true,mb_artist_id=$1 WHERE id=$2`, a, seed)
	solo := catalogSong(a, "Solo recording")
	solo.Weight = 1
	rows := []catalog.Record{solo}
	for i := range radio.CandidateLimit {
		song := catalogSong(b, fmt.Sprintf("Duet %d", i))
		song.ArtistMBIDs, song.Weight = []string{b, a}, 50
		rows = append(rows, song)
	}
	f.importRows(0, 1, rows...)
	grants := map[string]string{}
	for _, song := range rows {
		grants[song.MBID] = f.grant(song, false).SourceID
	}
	req, err := radio.NewContextRequest([]int64{seed}, nil, 1, radio.Playlist, radio.Context{Kind: "song", Sources: "catalog"})
	if err != nil {
		t.Fatal(err)
	}
	_, pool, err := db.NewLibraryRepository(f.db).RadioCandidates(t.Context(), f.account, req)
	if err != nil || len(pool) != radio.CandidateLimit {
		t.Fatalf("catalog window: %d, %v", len(pool), err)
	}
	for _, c := range pool {
		if c.Recording == nil || !slices.Equal(c.Recording.ArtistMBIDs, []string{b, a}) || c.Features.Preference != 0 || c.Features.LibraryMatch {
			t.Fatal("expected only collaborations with no personal fallback")
		}
	}
	get := contextRadio(t, f, starterProbe(func(key string) (*storage.ObjectInfo, error) {
		return &storage.ObjectInfo{Size: int64(len(f.objects.data[key]))}, nil
	}))
	body := fmt.Sprintf(`{"context":"song","seedTrackIds":[%d],"mode":"playlist","sources":"catalog","limit":1}`, seed)
	got := get(f.account, body)
	if len(got) != 1 || got[0].Recording == nil || got[0].Recording.MBID == solo.MBID || grants[got[0].Recording.MBID] != got[0].Recording.SourceID || got[0].Reason != "same_artist" {
		t.Errorf("expected granted collaboration via second credit, got %+v", got)
	}
	f.mustExec(`INSERT INTO weekly_profiles(user_id,state) VALUES($1,$2)`, f.account, `{"Artists":{"`+b+`":{"blocked":true}}}`)
	got = get(f.account, body)
	if len(got) != 1 || got[0].Recording == nil || got[0].Recording.MBID != solo.MBID || got[0].Reason != "same_artist" {
		t.Errorf("expected solo after blocking collaborator, got %+v", got)
	}
}

func TestContextRadioVerifiedCollaborationSeed(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	a := uuid.NewString()
	seed := catalogSong(uuid.NewString(), "Duet")
	seed.ArtistMBIDs = append(seed.ArtistMBIDs, a)
	f.importRows(0, 1, seed)
	add := newRadioSeed(t, f.db, t.Context())
	alias := add(f.account, "Solo", "Alias", "owned/alias", 180000, 0)
	f.mustExec(`UPDATE tracks SET mb_verified=true,mb_artist_id=$1 WHERE id=$2`, a, alias)
	get := contextRadio(t, f, radioPresentAudio{})
	got := get(f.account, fmt.Sprintf(`{"context":"song","seedMbid":%q,"mode":"playlist","sources":"library"}`, seed.MBID))
	if len(got) != 1 || got[0].Track == nil || got[0].Track.ID != alias || got[0].Reason != "same_artist" {
		t.Fatalf("expected owned solo via second seed credit, got %+v", got)
	}
}

func TestContextRadioOwnedCollaborationAtCutoff(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	a, b := uuid.NewString(), uuid.NewString()
	duet := catalogSong(b, "Duet")
	duet.ArtistMBIDs = append(duet.ArtistMBIDs, a)
	f.importRows(0, 1, duet)
	owned := f.owned(duet)
	f.mustExec(`UPDATE tracks SET mb_artist_id=$1 WHERE id=$2`, b, owned)
	seed := newRadioSeed(t, f.db, t.Context())(f.account, "Seed", "Solo", "owned/seed", 180000, 0)
	f.mustExec(`UPDATE tracks SET mb_verified=true,mb_artist_id=$1 WHERE id=$2`, a, seed)
	f.mustExec(`WITH added AS (
		INSERT INTO tracks(identity_hash,title,artist,storage_key,duration_ms,mb_verified,mb_artist_id)
		SELECT 'other-'||i,'Other '||i,'Solo','owned/other',180000,true,$2 FROM generate_series(1,$3::int) i RETURNING id)
		INSERT INTO user_library(user_id,track_id) SELECT $1,id FROM added`, f.account, uuid.NewString(), radio.CandidateLimit)
	get := contextRadio(t, f, radioPresentAudio{})
	got := get(f.account, fmt.Sprintf(`{"context":"song","seedTrackIds":[%d],"mode":"playlist","sources":"library","limit":1}`, seed))
	if len(got) != 1 || got[0].Track == nil || got[0].Track.ID != owned || got[0].Reason != "same_artist" {
		t.Fatalf("expected owned duet ahead of verified namesakes, got %+v", got)
	}
}

func TestContextRadioUnlinkedCatalogCreditAtCutoff(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	seed := catalogSong(uuid.NewString(), "Seed")
	seed.Artist = "Other artist"
	match := catalogSong(uuid.NewString(), "Unlinked")
	match.Artist, match.ArtistMBIDs = "OTHER\u00a0  Artist", nil
	// The popular rows have the seed's spelling but different verified IDs.
	f.grantCrowdedRadioWindow(match, seed)
	get := contextRadio(t, f, starterProbe(func(key string) (*storage.ObjectInfo, error) {
		return &storage.ObjectInfo{Size: int64(len(f.objects.data[key]))}, nil
	}))
	got := get(f.account, fmt.Sprintf(`{"context":"song","seedMbid":%q,"mode":"playlist","sources":"catalog"}`, seed.MBID))
	if len(got) != 1 || got[0].Recording == nil || got[0].Recording.MBID != match.MBID || got[0].Reason != "same_artist" {
		t.Fatalf("expected unlinked credit, not verified namesakes: %+v", got)
	}
}

func TestContextRadioVerifiedArtistAtOwnedCutoff(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	add := newRadioSeed(t, f.db, t.Context())
	seed := add(f.account, "Seed", "Café group", "owned/seed", 180000, 0)
	alias := add(f.account, "Alias", "Other name", "owned/alias", 180000, 0)
	unlinked := add(f.account, "Unlinked", "CAFE\u0301  \u00a0Group", "owned/unlinked", 180000, 0)
	f.mustExec(`UPDATE tracks SET mb_verified=true,mb_artist_id=$1 WHERE id IN ($2,$3)`, uuid.NewString(), seed, alias)
	// Newer namesakes have a conflicting identity. They cannot take the
	// context slots from either an alias or a genuinely unlinked credit.
	f.mustExec(`WITH added AS (
		INSERT INTO tracks(identity_hash,title,artist,storage_key,duration_ms,mb_verified,mb_artist_id)
		SELECT 'twin-'||i,'Twin '||i,'Café group','owned/twin',180000,true,$2 FROM generate_series(1,$3::int) i RETURNING id)
		INSERT INTO user_library(user_id,track_id) SELECT $1,id FROM added`, f.account, uuid.NewString(), radio.CandidateLimit)
	get := contextRadio(t, f, radioPresentAudio{})
	got := get(f.account, fmt.Sprintf(`{"context":"song","seedTrackIds":[%d],"mode":"playlist","sources":"library","limit":2}`, seed))
	for _, id := range []int64{alias, unlinked} {
		if !slices.ContainsFunc(got, func(c contextChoice) bool { return c.Track != nil && c.Track.ID == id && c.Reason == "same_artist" }) {
			t.Errorf("lost same-artist track %d at owned cutoff", id)
		}
	}
}

func TestContextRadioLibraryBeforeCatalogCutoff(t *testing.T) {
	for _, scenario := range []string{"resolved", "credit", "normalized", "selected", "full"} {
		t.Run(scenario, func(t *testing.T) {
			f := newCatalogFixture(t, CatalogOptions{})
			saved := catalogSong(uuid.NewString(), "Saved")
			saved.Artist = "Local group"
			follow := catalogSong(saved.ArtistMBIDs[0], "Follow-up")
			follow.Artist, follow.Weight = saved.Artist, 1
			if scenario == "normalized" {
				saved.Artist, follow.Artist = "Café group", "CAFE\u0301  \u00a0Group"
			}
			if scenario == "selected" {
				saved.Artist, follow.Artist = "Local   group", "Local   group"
			}
			other := catalogSong(uuid.NewString(), "Imported")
			other.Artist = "Imported group"
			seed := newRadioSeed(t, f.db, t.Context())
			id := seed(f.account, saved.Title, saved.Artist, "owned/saved", 180000, 0)
			rows := []catalog.Record{other}
			imports := []taste.Song{{Artist: other.Artist, Title: other.Title, Weight: 100}}
			var selection string
			switch scenario {
			case "full":
				// Require the resolved ID path independently of credit spelling.
				follow.Artist = "Alternate credit"
				for i := range taste.MaxSongs - 1 {
					imports = append(imports, taste.Song{Artist: fmt.Sprintf("Supplement %d", i), Title: "Known", Weight: 99})
				}
				fallthrough
			case "resolved":
				rows = append(rows, saved)
			case "selected":
				// The other artist now has Library evidence too. The unlinked
				// selection must lead the shortlist, not just the final sort.
				seed(f.account, other.Title, other.Artist, "owned/other", 180000, 0)
				selection = fmt.Sprintf(`,"seedTrackIds":[%d]`, id)
			}
			var popular []catalog.Record
			for i := range radio.CandidateLimit {
				song := catalogSong(other.ArtistMBIDs[0], fmt.Sprintf("Popular %d", i))
				song.Artist, song.Weight = other.Artist, 50
				popular = append(popular, song)
			}
			rows = append(rows, follow)
			f.importRows(0, 1, append(rows, popular...)...)
			want := f.grant(follow, false)
			grants := map[string]string{}
			for _, song := range popular {
				grants[song.MBID] = f.grant(song, false).SourceID
			}
			if summary := importsOf(t, f, f.account, replaceImport("none", "spotify", imports...)); summary.SongCount != len(imports) {
				t.Fatalf("imported %d of %d", summary.SongCount, len(imports))
			}
			get := contextRadio(t, f, starterProbe(func(key string) (*storage.ObjectInfo, error) {
				return &storage.ObjectInfo{Size: int64(len(f.objects.data[key]))}, nil
			}))
			seconds := map[string]bool{}
			for _, v := range []int{0, 1, 49} {
				body := fmt.Sprintf(`{"context":"library","mode":"playlist","sources":"catalog","limit":1,"variation":%d%s`, v, selection)
				got := get(f.account, body+`}`)
				if len(got) != 1 || got[0].Recording == nil || got[0].Recording.MBID != follow.MBID || got[0].Recording.SourceID != want.SourceID {
					t.Errorf("variation %d lost Library recording %s before limit", v, follow.MBID)
				}
				next := get(f.account, body+`,"offset":1}`)
				if len(next) != 1 || next[0].Recording == nil || next[0].Recording.SourceID == "" || grants[next[0].Recording.MBID] != next[0].Recording.SourceID {
					t.Fatalf("variation %d lost supplemental grant", v)
				}
				seconds[next[0].Recording.MBID] = true
			}
			if len(seconds) < 2 {
				t.Error("refresh did not vary the crowded artist")
			}
			f.count("play_events", 0)
		})
	}
}

func TestContextRadioLibraryBeforeOwnedCutoff(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	known := catalogSong(uuid.NewString(), "First")
	known.Artist = "Local"
	linked := catalogSong(known.ArtistMBIDs[0], "Archive")
	linked.Artist = "Alias"
	f.importRows(0, 1, known, linked)
	archive := f.owned(linked)
	seed := newRadioSeed(t, f.db, t.Context())
	first := seed(f.account, "First", "Local", "owned/first", 180000, 0)
	second := seed(f.account, "Second", "Local", "owned/second", 180000, 0)
	// Higher IDs but older memberships than the 512-save window.
	f.mustExec(`WITH added AS (
		INSERT INTO tracks(identity_hash,title,artist,storage_key,duration_ms)
		SELECT 'old-'||i,'Track '||i,'Imported','owned/old',180000 FROM generate_series(1,$2::int) i RETURNING id)
		INSERT INTO user_library(user_id,track_id,added_at) SELECT $1,id,now()-interval '1 day' FROM added`, f.account, radio.CandidateLimit)
	f.mustExec(`WITH added AS (
		INSERT INTO tracks(identity_hash,title,artist,storage_key,duration_ms)
		SELECT 'single-'||i,'Single','Solo '||i,'owned/single',180000 FROM generate_series(1,510) i RETURNING id)
		INSERT INTO user_library(user_id,track_id) SELECT $1,id FROM added`, f.account)
	importsOf(t, f, f.account, replaceImport("none", "spotify", taste.Song{Artist: "Imported", Title: "Known", Weight: 100}))
	get := contextRadio(t, f, radioPresentAudio{})
	got := get(f.account, fmt.Sprintf(`{"context":"library","mode":"playlist","sources":"library","limit":3,"excludeTrackIds":[%d]}`, archive))
	if len(got) != 3 || got[0].Track == nil || got[1].Track == nil || got[2].Track == nil ||
		!slices.Contains([]int64{first, second}, got[0].Track.ID) || !slices.Contains([]int64{first, second}, got[1].Track.ID) || got[0].Track.ID == got[1].Track.ID || got[2].Track.Artist != "Imported" {
		t.Fatal("expected both Library matches, then an import-backed choice")
	}
	// With only the older copy and imported artist left in the pool, an
	// alternate display credit must not erase the catalog relationship.
	got = get(f.account, fmt.Sprintf(`{"context":"library","mode":"playlist","sources":"library","limit":1,"excludeTrackIds":[%d,%d]}`, first, second))
	if len(got) != 1 || got[0].Track == nil || got[0].Track.ID != archive {
		t.Fatal("lost linked owned recording before scoring")
	}
}

func TestContextRadioNormalizedOwnedCutoff(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	seed := newRadioSeed(t, f.db, t.Context())
	follow := seed(f.account, "Follow-up", "CAFE\u0301  \u00a0Group", "owned/follow", 180000, 0)
	// Enough newer imported-artist tracks to crowd out an unlinked match.
	f.mustExec(`WITH added AS (
		INSERT INTO tracks(identity_hash,title,artist,storage_key,duration_ms)
		SELECT 'old-'||i,'Track '||i,'Imported group','owned/old',180000 FROM generate_series(1,$2::int) i RETURNING id)
		INSERT INTO user_library(user_id,track_id) SELECT $1,id FROM added`, f.account, radio.CandidateLimit)
	// Fill the save window. Equivalent spellings of a lone save's own
	// title must not consume the Library tier ahead of the follow-up.
	seed(f.account, "First", "Café group", "owned/first", 180000, 0)
	f.mustExec(`WITH added AS (
		INSERT INTO tracks(identity_hash,title,artist,storage_key,duration_ms)
		SELECT 'single-'||i,$2,'Solo '||i,'owned/single',180000 FROM generate_series(1,511) i RETURNING id)
		INSERT INTO user_library(user_id,track_id) SELECT $1,id FROM added`, f.account, "E\u0301tude   one")
	importsOf(t, f, f.account, replaceImport("none", "spotify", taste.Song{Artist: "Imported group", Title: "Known", Weight: 100}))
	get := contextRadio(t, f, radioPresentAudio{})
	got := get(f.account, `{"context":"library","mode":"playlist","sources":"library","limit":2}`)
	if len(got) != 2 || got[0].Track == nil || got[0].Track.ID != follow || got[1].Track == nil || got[1].Track.Artist != "Imported group" {
		t.Fatal("expected normalized Library follow-up before supplemental import, without lone-save self-credit")
	}
}

func TestContextRadioPlaylistBeatsCatalogPopularityBeforeScoring(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	artist := uuid.NewString()
	match := catalogSong(artist, "Deep cut")
	anchor := f.owned(catalogSong(artist, "In the playlist"))
	f.mustExec(`UPDATE tracks SET mb_artist_id=$1,artist='Alternate spelling' WHERE id=$2`, artist, anchor)
	f.grantCrowdedRadioWindow(match)
	get := contextRadio(t, f, starterProbe(func(key string) (*storage.ObjectInfo, error) {
		return &storage.ObjectInfo{Size: int64(len(f.objects.data[key]))}, nil
	}))
	got := get(f.account, fmt.Sprintf(`{"context":"playlist","playlistId":%d,"mode":"playlist","sources":"all"}`, f.playlist(anchor)))
	if len(got) != 1 || got[0].Recording == nil || got[0].Recording.MBID != match.MBID {
		t.Fatalf("playlist artist missing from granted recordings: %+v", got)
	}
}

func TestContextRadioCatalogFollowsSelectedSong(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	a, b := catalogSong(uuid.NewString(), "Selected"), catalogSong(uuid.NewString(), "Earlier")
	x, y := catalogSong(uuid.NewString(), "Related to A"), catalogSong(uuid.NewString(), "Related to B")
	x.Artist, y.Artist = "Artist X", "Artist Y"
	a.RelatedMBIDs, b.RelatedMBIDs = []string{x.MBID}, []string{y.MBID}
	f.importRows(0, 1, a, b, x, y)
	first, second := f.owned(a), f.owned(b)
	f.grant(x, false)
	f.grant(y, false)
	get := contextRadio(t, f, starterProbe(func(key string) (*storage.ObjectInfo, error) {
		return &storage.ObjectInfo{Size: int64(len(f.objects.data[key]))}, nil
	}))
	for _, tc := range []struct {
		seeds string
		want  string
	}{
		{fmt.Sprintf("%d,%d", first, second), x.MBID},
		{fmt.Sprintf("%d,%d", second, first), y.MBID},
	} {
		rows := get(f.account, fmt.Sprintf(`{"context":"song","seedTrackIds":[%s],"mode":"playlist","sources":"catalog"}`, tc.seeds))
		if len(rows) != 2 || rows[0].Recording == nil || rows[0].Recording.MBID != tc.want || rows[0].Reason != "related_song" {
			t.Errorf("selected order %s did not lead with the related recording %s", tc.seeds, tc.want)
		}
	}
	// Filtering unlinked tracks during catalog expansion must not promote
	// the third seed to the position of the actual selection.
	seed := newRadioSeed(t, f.db, t.Context())
	selected := seed(f.account, "Unlinked", x.Artist, "radio/front", 180000, 0)
	middle := seed(f.account, "Local", "Another", "radio/middle", 180000, 0)
	rows := get(f.account, fmt.Sprintf(`{"context":"song","seedTrackIds":[%d,%d,%d],"mode":"playlist","sources":"catalog"}`, selected, middle, second))
	if len(rows) != 2 || rows[0].Recording == nil || rows[0].Recording.MBID != x.MBID || rows[0].Reason != "same_artist" {
		t.Fatal("an older catalog seed overrode the selected unlinked song")
	}
}

func TestContextRadioKeepsPlayableCopiesThroughConfirmation(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	seed := newRadioSeed(t, f.db, t.Context())
	p := f.playlist(seed(f.account, "Opening", "The Quartet", "seed", 180000, 0))
	track := catalogSong(uuid.NewString(), "Another performance")
	a, b := f.owned(track), f.owned(track)
	f.mustExec(`UPDATE tracks SET artist='The Quartet',storage_key=CASE WHEN id=$1 THEN 'preferred' ELSE 'second' END WHERE id IN ($1,$2)`, a, b)
	fallback := seed(f.account, "Favorite", "Other artist", "fallback", 180000, 0)
	profileOf(t, f, f.account, `{"revision":"none","songs":[{"artist":"Other artist","title":"Favorite","weight":100}]}`)
	body := fmt.Sprintf(`{"context":"playlist","playlistId":%d,"mode":"playlist","sources":"all"}`, p)
	for _, tc := range []struct {
		name string
		want []int64
	}{
		{"both available", []int64{a, fallback}},
		{"missing object", []int64{b, fallback}},
		{"membership changed", []int64{b, fallback}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			get := contextRadio(t, f, starterProbe(func(key string) (*storage.ObjectInfo, error) {
				if key == "preferred" {
					switch tc.name {
					case "missing object":
						return nil, nil
					case "membership changed":
						if _, err := f.db.Exec(`DELETE FROM user_library WHERE track_id=$1 AND user_id=$2`, a, f.account); err != nil {
							return nil, err
						}
					}
				}
				return &storage.ObjectInfo{Size: 4096}, nil
			}))
			var got []int64
			for _, row := range get(f.account, body) {
				got = append(got, row.Track.ID)
			}
			if !slices.Equal(got, tc.want) {
				t.Fatalf("confirmed IDs %v, want %v", got, tc.want)
			}
		})
	}
}

func TestContextRadioExcludesAlreadyQueuedRecordingCopies(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	song := catalogSong(uuid.NewString(), "Also queued")
	queued, duplicate := f.owned(song), f.owned(song)
	other := newRadioSeed(t, f.db, t.Context())(f.account, "Fresh", "Trio", "radio/next", 180000, 0)
	get := contextRadio(t, f, radioPresentAudio{})
	body := fmt.Sprintf(`{"context":"library","mode":"playlist","sources":"library","excludeTrackIds":[%d]}`, queued)
	if got := get(f.account, body); len(got) != 1 || got[0].Track.ID != other {
		t.Fatalf("another copy of a queued song reappeared: %+v", got)
	}
	f.mustExec(`UPDATE user_library SET user_id=$1 WHERE track_id=$2`, f.other, queued)
	if got := get(f.account, body); len(got) != 2 || !slices.ContainsFunc(got, func(r contextChoice) bool { return r.Track.ID == duplicate }) {
		t.Fatal("a foreign track ID influenced this listener's exclusions")
	}
}
