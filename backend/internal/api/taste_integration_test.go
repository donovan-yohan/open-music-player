package api

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/google/uuid"
)

const tastePath = "me/discovery/taste"

type tasteReceipt struct {
	Revision string                           `json:"revision"`
	Songs    int                              `json:"songCount"`
	Artists  int                              `json:"artistCount"`
	Online   int                              `json:"onlineArtistCount"`
	CanMatch bool                             `json:"canMatch"`
	Samples  []struct{ Artist, Title string } `json:"samples"`
}

func tasteRequest(t *testing.T, f *catalogFixture, user uuid.UUID, path string, body any, status int) []byte {
	t.Helper()
	w := f.send(user, path, body)
	if w.Code != status || w.Header().Get("Cache-Control") != "private, no-store" {
		t.Fatalf("%s status=%d, want %d, cache=%q: %.150s", path, w.Code, status, w.Header().Get("Cache-Control"), w.Body.String())
	}
	return w.Body.Bytes()
}

func profileOf(t *testing.T, f *catalogFixture, user uuid.UUID, body any) tasteReceipt {
	t.Helper()
	var receipt tasteReceipt
	if err := json.Unmarshal(tasteRequest(t, f, user, tastePath, body, 200), &receipt); err != nil {
		t.Fatal(err)
	}
	return receipt
}

func TestTasteImportAccountBoundary(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	for _, method := range []string{"GET", "POST"} {
		w := httptest.NewRecorder()
		f.router.ServeHTTP(w, httptest.NewRequest(method, "/api/v1/"+tastePath, nil))
		if w.Code != http.StatusUnauthorized || w.Header().Get("Cache-Control") != "private, no-store" {
			t.Fatal(w.Code, w.Header())
		}
	}
	if p := profileOf(t, f, f.account, nil); p.Revision != "none" || p.Songs != 0 || p.Samples == nil {
		t.Fatal(p)
	}
	const first = `{"revision":"none","songs":[{"artist":"Glass Piers","title":"Station","weight":70},{"artist":"Rain","title":"North","weight":90},{"artist":"Rain","title":"South","weight":12}]}`
	p := profileOf(t, f, f.account, first)
	if p.Songs != 3 || p.Artists != 2 || p.Online != 0 || len(p.Samples) != 2 || p.Samples[0].Title != "North" || p.Samples[1].Artist != "Glass Piers" || uuid.Validate(p.Revision) != nil {
		t.Fatalf("receipt %+v", p)
	}
	if other := profileOf(t, f, f.other, nil); other.Songs != 0 || other.Revision != "none" {
		t.Fatal("foreign profile")
	}
	tasteRequest(t, f, f.other, tastePath, map[string]any{"revision": p.Revision, "remove": true}, 409)
	tasteRequest(t, f, f.account, tastePath, first, 409)
	if again := profileOf(t, f, f.account, strings.Replace(first, "none", p.Revision, 1)); again.Revision != p.Revision || again.Songs != 3 {
		t.Fatal("re-import multiplied evidence", again)
	}
	if err := f.db.Migrate(); err != nil {
		t.Fatal(err)
	}
	if saved := profileOf(t, f, f.account, nil); saved.Revision != p.Revision || saved.Songs != 3 {
		t.Fatal("lost after migration", saved)
	}
	q := profileOf(t, f, f.account, map[string]any{"revision": p.Revision, "songs": []any{map[string]any{"artist": "Snow", "title": "Green", "weight": 34}}})
	if q.Revision == p.Revision || q.Songs != 1 || q.Samples[0].Artist != "Snow" {
		t.Fatal(q)
	}
	tasteRequest(t, f, f.account, tastePath, map[string]any{"revision": p.Revision, "remove": true}, 409)
	empty := profileOf(t, f, f.account, map[string]any{"revision": q.Revision, "remove": true})
	if empty.Songs != 0 || empty.Artists != 0 || len(empty.Samples) != 0 || empty.Revision == "none" || empty.Revision == q.Revision {
		t.Fatal(empty)
	}
	tasteRequest(t, f, f.account, tastePath, first, 409)
	f.count(`taste_profiles WHERE user_id=$1 AND (songs IS NOT NULL OR online_artists IS NOT NULL)`, 0, f.account)
	for _, table := range []string{"user_library", "play_events", "track_favorites", "playlists", "weekly_profiles"} {
		f.count(table+" WHERE user_id=$1", 0, f.account)
	}
	f.mustExec(`DELETE FROM users WHERE id=$1`, f.account)
	f.count(`taste_profiles WHERE user_id=$1`, 0, f.account)
}

func TestTasteRemovalFencesAnUnpublishedFirstImport(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	before := profileOf(t, f, f.account, nil)
	removed := profileOf(t, f, f.account, map[string]any{"revision": before.Revision, "remove": true})
	if removed.Songs != 0 || removed.Revision == before.Revision || uuid.Validate(removed.Revision) != nil {
		t.Fatalf("removal did not retire the first review: %+v", removed)
	}
	const delayed = `{"revision":"none","songs":[{"artist":"Glass Piers","title":"Paper","weight":50}]}`
	tasteRequest(t, f, f.account, tastePath, delayed, 409)
	if p := profileOf(t, f, f.account, nil); p.Revision != removed.Revision || p.Songs != 0 {
		t.Fatal(p)
	}
	if p := profileOf(t, f, f.account, strings.Replace(delayed, "none", removed.Revision, 1)); p.Songs != 1 {
		t.Fatal(p)
	}
}

func TestTasteImportRejectsRawOrAmbiguousInput(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	const song = `{"artist":"Pines","title":"Train","weight":8}`
	p := profileOf(t, f, f.account, `{"revision":"none","songs":[`+song+`]}`)
	valid := fmt.Sprintf(`{"revision":%q,"songs":[%s]}`, p.Revision, song)
	for _, body := range []string{
		`{"revision":"none","songs":[]}`, `{"revision":"none","remove":false}`, `{"revision":"none","remove":null}`,
		`{"revision":"none","songs":null}`, `{"revision":"none","songs":[null]}`, `{"songs":[` + song + `]}`,
		`{"revision":"none","revision":"none","songs":[` + song + `]}`, `{"revision":"NONE","songs":[` + song + `]}`,
		strings.Replace(valid, `"songs"`, `"remove":true,"songs"`, 1), strings.Replace(valid, `"songs"`, `"Songs"`, 1),
		strings.Replace(valid, `"artist"`, `"time":"2010-02-02","artist"`, 1), strings.Replace(valid, `"artist"`, `"artist":"Wrong","artist"`, 1),
		strings.Replace(valid, `"artist"`, `"Artist"`, 1), strings.Replace(valid, `"songs"`, `"userId":"`+f.other.String()+`","songs"`, 1),
		strings.Replace(valid, `8}`, `101}`, 1), strings.Replace(valid, `8}`, `0}`, 1), strings.Replace(valid, `Train`, `https://example.test`, 1),
		strings.Replace(valid, "Pines", "Unknown Artist", 1), strings.Replace(valid, "Train", `Track\nname`, 1), strings.Replace(valid, "Train", strings.Repeat("音", 81), 1),
		strings.Replace(valid, song, song+","+strings.Replace(song, "Train", "TRAIN", 1), 1),
		strings.Replace(valid, song, strings.Repeat(song+",", 2048)+song, 1), valid + "{}", valid + strings.Repeat(" ", 2<<20),
	} {
		tasteRequest(t, f, f.account, tastePath, body, 400)
	}
	tasteRequest(t, f, f.account, tastePath+"?userId=other", nil, 400)
	if saved := profileOf(t, f, f.account, nil); saved.Revision != p.Revision || saved.Songs != 1 {
		t.Fatal("invalid import changed profile")
	}
}

func TestTasteImportCompetingReviewsAndFullProfile(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	start := make(chan struct{})
	results := make(chan int, 2)
	for _, title := range []string{"West", "East"} {
		body := fmt.Sprintf(`{"revision":"none","songs":[{"artist":"Sun","title":%q,"weight":9}]}`, title)
		go func() {
			<-start
			results <- f.send(f.account, tastePath, body).Code
		}()
	}
	close(start)
	a, b := <-results, <-results
	if min(a, b) != 200 || max(a, b) != 409 {
		t.Fatalf("competing imports: %d %d", a, b)
	}
	p := profileOf(t, f, f.account, nil)
	songs := make([]any, 2048)
	for i := range songs {
		songs[i] = map[string]any{"artist": strings.Repeat("夜", 52) + fmt.Sprintf("%04d", i), "title": strings.Repeat("海", 80), "weight": 100}
	}
	saved := profileOf(t, f, f.account, map[string]any{"revision": p.Revision, "songs": songs})
	if saved.Songs != len(songs) || saved.Artists != len(songs) || len(saved.Samples) != 3 {
		t.Fatal("full profile was truncated")
	}
	if again := profileOf(t, f, f.account, nil); again.Songs != saved.Songs || again.Revision != saved.Revision {
		t.Fatal("full profile didn't persist")
	}
}
