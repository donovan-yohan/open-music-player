package api

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/db"
)

func TestTasteRadioUsesOnlyThisListenerAndMixUsesLocalAnalysis(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	ctx := t.Context()
	seed := newRadioSeed(t, f.db, ctx)
	anchor := seed(f.account, "Anchor", "Breakwater", "radio/start", 180000, 120)
	first := seed(f.account, "Cold", "Fog", "radio/cold", 200000, 120)
	preferred := seed(f.account, "North", "Rain", "radio/north", 180000, 120)
	_ = seed(f.account, "Station", "Glass Piers", "radio/station", 180000, 88)
	if _, err := f.db.ExecContext(ctx, `INSERT INTO user_library(user_id,track_id) SELECT $1,track_id FROM user_library WHERE user_id=$2`, f.other, f.account); err != nil {
		t.Fatal(err)
	}
	s := newRadioWireServer(t, NewRadioHandlers(db.NewLibraryRepository(f.db), radioPresentAudio{}), nil)
	check := func(owner uuid.UUID, mode string, winner int64) {
		t.Helper()
		body := fmt.Sprintf(`{"seedTrackIds":[%d],"mode":%q,"limit":10}`, anchor, mode)
		status, _, raw := radioWirePost(t, s, radioRecommendationsPath, signNearbyTestToken(t, owner, radioFixtureSecret), body)
		var response radioResponse
		if status != 200 || json.Unmarshal([]byte(raw), &response) != nil || len(response.Recommendations) != 2 ||
			response.Recommendations[0].Track.ID != winner || strings.Contains(raw, "Station") || strings.Contains(raw, "weight") {
			t.Fatalf("%s: want two eligible tracks, first %d; got %d %s", mode, winner, status, raw)
		}
	}
	check(f.account, "playlist", first)
	p := profileOf(t, f, f.account, `{"revision":"none","songs":[{"artist":"Rain","title":"North","weight":70},{"artist":"Glass Piers","title":"Station","weight":100}]}`)
	check(f.account, "playlist", preferred)
	check(f.other, "playlist", first)
	check(f.account, "mix", preferred)
	check(f.other, "mix", first)
	if _, err := f.db.ExecContext(ctx, `UPDATE tracks SET genre=CASE WHEN id=$1 THEN 'rock' ELSE 'Deep House' END`, first); err != nil {
		t.Fatal(err)
	}
	if _, err := f.db.ExecContext(ctx, `UPDATE track_analysis SET summary_json = summary_json || CASE WHEN track_id=$1 THEN '{"energy":0.9}'::jsonb ELSE '{"energy":{"value":0.1}}'::jsonb END`, first); err != nil {
		t.Fatal(err)
	}
	check(f.account, "mix", preferred)
	profileOf(t, f, f.account, map[string]any{"revision": p.Revision, "remove": true})
	check(f.account, "playlist", first)
	check(f.account, "mix", preferred)
}
