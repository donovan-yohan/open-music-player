package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/discovery"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
	"github.com/openmusicplayer/backend/internal/taste"
)

type tasteProvider struct {
	artist  uuid.UUID
	matches []string
	feeds   int
	fail    bool
	wait    func()
	before  func()
	rows    []musicbrainz.LocalRecording
}

func (p *tasteProvider) SearchTasteMatch(ctx context.Context, title, artist string, admit func(context.Context) error) ([]musicbrainz.LocalRecording, error) {
	if p.wait != nil {
		p.wait()
	}
	if err := admit(ctx); err != nil {
		return nil, err
	}
	p.matches = append(p.matches, artist+"/"+title)
	if p.before != nil {
		p.before()
	}
	row := musicbrainz.LocalRecording{ID: uuid.NewString(), Title: title, Artist: artist, ArtistID: p.artist.String()}
	switch artist {
	case "Duplicate":
		other := row
		other.ArtistID = uuid.NewString()
		return []musicbrainz.LocalRecording{row, other}, nil
	case "Miss":
		row.Title += " (Live)"
	}
	return []musicbrainz.LocalRecording{row}, nil
}
func (p *tasteProvider) SearchTasteRecordings(ctx context.Context, ids []uuid.UUID, from, through time.Time, admit func(context.Context) error) ([]musicbrainz.LocalRecording, error) {
	if p.wait != nil {
		p.wait()
	}
	if err := admit(ctx); err != nil {
		return nil, err
	}
	p.feeds++
	if p.before != nil {
		p.before()
	}
	if p.fail || len(ids) != 1 || ids[0] != p.artist || (from.IsZero() != through.IsZero()) || (!from.IsZero() && !from.AddDate(0, 0, 89).Equal(through)) {
		return nil, errors.New("provider unavailable")
	}
	if !from.IsZero() {
		return p.rows[:1], nil
	}
	return p.rows[1:], nil
}

const tasteReview = `{"revision":"none","songs":[{"artist":"Wave","title":"Here","weight":84},{"artist":"Duplicate","title":"Name","weight":30},{"artist":"Miss","title":"Take","weight":18},{"artist":"Private","title":"Not reviewed","weight":12}]}`

func onlineFixture(t *testing.T) (*catalogFixture, *tasteProvider) {
	f := newCatalogFixture(t, CatalogOptions{})
	p := &tasteProvider{artist: uuid.New()}
	for _, title := range []string{"Fresh", "New to me", "Here", "Foreign artist", "No day", "Old recording", "Tomorrow"} {
		r := musicbrainz.LocalRecording{ID: uuid.NewString(), ArtistID: p.artist.String(), Artist: "Wave", Title: title, DurationMS: 36000, FirstReleaseDate: "2020-01-02"}
		switch title {
		case "Fresh":
			r.FirstReleaseDate = time.Now().UTC().Format(time.DateOnly)
		case "Tomorrow":
			r.FirstReleaseDate = time.Now().UTC().AddDate(0, 0, 1).Format(time.DateOnly)
		case "Foreign artist":
			r.ArtistID = uuid.NewString()
		case "No day":
			r.FirstReleaseDate = "2020-03"
		}
		p.rows = append(p.rows, r)
	}
	f.router.catalog.TasteOnline = discovery.NewTasteService(f.db, p)
	return f, p
}

func matchTaste(t *testing.T, f *catalogFixture, revision string, enabled bool) tasteReceipt {
	t.Helper()
	var out tasteReceipt
	if err := json.Unmarshal(tasteRequest(t, f, f.account, tastePath+"/match", map[string]any{"revision": revision, "enabled": enabled}, 200), &out); err != nil {
		t.Fatal(err)
	}
	return out
}

func TestTasteOnlineExplicitConsentAndDailyRead(t *testing.T) {
	f, provider := onlineFixture(t)
	p := profileOf(t, f, f.account, tasteReview)
	if !p.CanMatch || p.Online != 0 || len(p.Samples) != 3 || picksOf(t, f, f.account).Status != "no_catalog" || len(provider.matches)+provider.feeds != 0 {
		t.Fatalf("cold start: %+v", p)
	}
	for _, body := range []string{`{"revision":"none","enabled":true}`, `{"revision":"` + p.Revision + `"}`, `{"revision":"` + p.Revision + `","enabled":true,"title":"Tamper"}`} {
		tasteRequest(t, f, f.account, tastePath+"/match", body, 400)
	}
	tasteRequest(t, f, f.other, tastePath+"/match", map[string]any{"revision": p.Revision, "enabled": true}, 409)
	on := matchTaste(t, f, p.Revision, true)
	if on.Revision == p.Revision || on.Online != 1 || on.CanMatch || strings.Join(provider.matches, ",") != "Wave/Here,Duplicate/Name,Miss/Take" || provider.feeds != 0 {
		t.Fatal(on, provider.matches)
	}
	if again := profileOf(t, f, f.account, strings.Replace(tasteReview, "none", on.Revision, 1)); again.Revision != on.Revision || again.Online != 1 {
		t.Fatal("reimport changed links")
	}
	for n := 0; n < 2; n++ {
		page := picksOf(t, f, f.account)
		if page.Source != "musicbrainz" || page.Status != "ready" || len(page.Releases) != 1 || page.Releases[0].Title != "Fresh" || len(page.Songs) != 3 || provider.feeds != 2 {
			t.Fatalf("picks: %+v calls=%d", page, provider.feeds)
		}
		for _, e := range append(page.Songs, page.Releases...) {
			if e.TrackID != 0 || e.CanSave || e.SourceID != "" || e.Title == "Here" || e.Title == "Foreign artist" || e.Title == "Tomorrow" {
				t.Fatal(e)
			}
		}
		// A cold process sees the same daily claim.
		f.router.catalog.TasteOnline = discovery.NewTasteService(f.db, provider)
	}
	known := catalogSong(provider.artist.String(), "Fresh")
	known.MBID = provider.rows[0].ID
	f.owned(known)
	f.mustExec(`INSERT INTO weekly_profiles(user_id,state) VALUES($1,$2)`, f.account, `{"Feedback":{"`+provider.rows[1].ID+`":{"vote":"down"}}}`)
	if page := picksOf(t, f, f.account); len(page.Releases) != 0 || len(page.Songs) != 2 || provider.feeds != 2 {
		t.Fatal("cached eligibility reused", page)
	}
	off := matchTaste(t, f, on.Revision, false)
	if off.Online != 0 || off.Songs != 4 || !off.CanMatch || picksOf(t, f, f.account).Status != "no_catalog" {
		t.Fatal(off)
	}
	f.count(`release_radar_daily WHERE user_id=$1 AND source=$2 AND candidates IS NULL AND phase='failed'`, 1, f.account, taste.DailySource)
	relinked := matchTaste(t, f, off.Revision, true)
	if page := picksOf(t, f, f.account); page.Status != "cooldown" || provider.feeds != 2 || len(page.Songs) != 0 {
		t.Fatal("renewed daily quota", page)
	}
	f.mustExec(`UPDATE release_radar_daily SET attempted_at=clock_timestamp()-INTERVAL '25 hours' WHERE user_id=$1 AND source=$2`, f.account, taste.DailySource)
	provider.fail = true
	for range 2 {
		if page := picksOf(t, f, f.account); page.Status != "cooldown" || provider.feeds != 3 {
			t.Fatal(page, provider.feeds)
		}
	}
	f.count(`release_radar_daily WHERE user_id=$1 AND source=$2 AND phase='failed' AND provider_failure_token IS NULL`, 1, f.account, taste.DailySource)
	profileOf(t, f, f.account, map[string]any{"revision": relinked.Revision, "remove": true})
	if page := picksOf(t, f, f.account); page.Status != "no_profile" || provider.feeds != 3 {
		t.Fatal(page)
	}
}

func TestTasteOnlineRetireInFlightRequests(t *testing.T) {
	for _, step := range []string{"match", "daily", "match-queued", "daily-queued"} {
		t.Run(step, func(t *testing.T) {
			f, provider := onlineFixture(t)
			p := profileOf(t, f, f.account, tasteReview)
			if strings.HasPrefix(step, "daily") {
				p = matchTaste(t, f, p.Revision, true)
			}
			provider.before = func() {
				provider.before = nil
				profileOf(t, f, f.account, map[string]any{"revision": p.Revision, "remove": true})
			}
			want := 1
			if strings.HasSuffix(step, "-queued") {
				provider.wait, provider.before = provider.before, nil
				want = 0
			}
			if strings.HasPrefix(step, "match") {
				tasteRequest(t, f, f.account, tastePath+"/match", fmt.Sprintf(`{"revision":%q,"enabled":true}`, p.Revision), 409)
				if len(provider.matches) != want {
					t.Fatal("sent next private title after revocation")
				}
			} else {
				tasteRequest(t, f, f.account, picksPath, nil, 409)
				if provider.feeds != want {
					t.Fatal("sent further requests after revocation")
				}
			}
			if page := picksOf(t, f, f.account); page.Status != "no_profile" {
				t.Fatal(page)
			}
			f.count(`release_radar_daily WHERE user_id=$1 AND candidates IS NOT NULL`, 0, f.account)
		})
	}
}

func TestTasteWithdrawalRetiresPendingArtistSearch(t *testing.T) {
	for _, timing := range []string{"queued", "sent"} {
		t.Run(timing, func(t *testing.T) {
			f, provider := onlineFixture(t)
			p := profileOf(t, f, f.account, tasteReview)
			var off tasteReceipt
			withdraw := func() {
				provider.wait, provider.before = nil, nil
				off = matchTaste(t, f, p.Revision, false)
			}
			want := 0
			if timing == "queued" {
				provider.wait = withdraw
			} else {
				provider.before = withdraw
				want = 1
			}
			tasteRequest(t, f, f.account, tastePath+"/match", map[string]any{"revision": p.Revision, "enabled": true}, 409)
			after := profileOf(t, f, f.account, nil)
			if off.Revision == p.Revision || off.Revision != after.Revision || after.Online != 0 || after.Songs != p.Songs ||
				len(provider.matches) != want || picksOf(t, f, f.account).Status != "no_catalog" || provider.feeds != 0 {
				t.Fatal("withdrawal did not retire stale consent", off, after, provider.matches)
			}
			if linked := matchTaste(t, f, after.Revision, true); linked.Online != 1 {
				t.Fatal("fresh confirmation did not work", linked)
			}
		})
	}
}

func TestTasteOnlinePublishedCatalogWins(t *testing.T) {
	f, provider := onlineFixture(t)
	p := profileOf(t, f, f.account, tasteReview)
	f.importRows(0, 1, catalogSong(provider.artist.String(), "Other"))
	tasteRequest(t, f, f.account, tastePath+"/match", map[string]any{"revision": p.Revision, "enabled": true}, 409)
	if profileOf(t, f, f.account, nil).CanMatch || picksOf(t, f, f.account).Source != "catalog" || len(provider.matches)+provider.feeds != 0 {
		t.Fatal("publication miss sent a query")
	}
}
