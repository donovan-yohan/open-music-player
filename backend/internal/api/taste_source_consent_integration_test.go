package api

import (
	"encoding/json"
	"reflect"
	"slices"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/taste"
)

func linkImports(t *testing.T, f *catalogFixture, before importReceipt) importReceipt {
	t.Helper()
	var after importReceipt
	body := map[string]any{"revision": before.Revision, "enabled": true}
	if err := json.Unmarshal(tasteRequest(t, f, f.account, importsPath+"/match", body, 200), &after); err != nil {
		t.Fatal(err)
	}
	if after.Revision == before.Revision || after.OnlineArtistCount != 1 || after.CanMatch || !reflect.DeepEqual(before.Imports, after.Imports) || !slices.Equal(before.Samples, after.Samples) {
		t.Fatalf("unexpected match receipt: %+v", after)
	}
	return after
}

func TestTasteSourcesUpgradePopulatedPredecessor(t *testing.T) {
	f, provider := onlineFixture(t)
	// Restore the deployed schema, including PostgreSQL's generated check name.
	f.mustExec(`DROP TABLE taste_profiles;
	CREATE TABLE taste_profiles (
		user_id UUID PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
		revision UUID NOT NULL,
		songs JSONB CHECK (jsonb_typeof(songs)='array' AND jsonb_array_length(songs) BETWEEN 1 AND 2048 AND octet_length(songs::text) <= 2097152),
		online_artists UUID[] CHECK (songs IS NOT NULL AND cardinality(online_artists) BETWEEN 1 AND 3 OR online_artists IS NULL)
	)`)
	revision, tombstone := uuid.New(), uuid.New()
	const saved = `[{"artist":"Original","title":"Here","weight":60}]`
	f.mustExec(`INSERT INTO taste_profiles(user_id,revision,songs,online_artists) VALUES($1,$2,$3,ARRAY[$4::uuid]), ($5,$6,NULL,NULL)`, f.account, revision, saved, provider.artist, f.other, tombstone)
	for range 2 {
		if err := f.db.Migrate(); err != nil {
			t.Fatal(err)
		}
		f.count(`taste_profiles WHERE user_id=$1 AND revision=$2 AND songs=$3::jsonb AND online_artists=ARRAY[$4::uuid] AND spotify_songs IS NULL`, 1, f.account, revision, saved, provider.artist)
		f.count(`taste_profiles WHERE user_id=$1 AND revision=$2 AND songs IS NULL AND spotify_songs IS NULL AND online_artists IS NULL`, 1, f.other, tombstone)
	}
	p := importsOf(t, f, f.account, nil)
	if p.OnlineArtistCount != 1 || p.Imports["youtube"].SongCount != 1 || p.Revision != revision.String() {
		t.Fatal("old profile was not preserved", p)
	}
	wave := taste.Song{Artist: "Wave", Title: "Here", Weight: 68}
	both := importsOf(t, f, f.account, replaceImport(p.Revision, "spotify", wave))
	if both.OnlineArtistCount != 0 || !both.CanMatch || len(provider.matches) != 0 {
		t.Fatal("matching permission carried over", both)
	}
	one := importsOf(t, f, f.account, removeImport(both.Revision, "youtube"))
	linked := linkImports(t, f, one)
	if !slices.Equal(provider.matches, []string{"Wave/Here"}) || picksOf(t, f, f.account).Status != "ready" || provider.feeds != 2 {
		t.Fatal("Spotify-only matching failed", provider.matches, provider.feeds)
	}
	if again := importsOf(t, f, f.account, replaceImport(linked.Revision, "spotify", wave)); !reflect.DeepEqual(again, linked) {
		t.Fatal("reimport broke active links", again)
	}
	weaker := wave
	weaker.Weight = 24
	sameBlend := importsOf(t, f, f.account, replaceImport(linked.Revision, "youtube", weaker))
	if sameBlend.SongCount != 1 || sameBlend.OnlineArtistCount != 0 || sameBlend.Revision == linked.Revision || !slices.Equal(sameBlend.Samples, one.Samples) {
		t.Fatal("source change was mistaken for a retry", sameBlend)
	}
	f.count(`release_radar_daily WHERE user_id=$1 AND source=$2 AND phase='failed' AND candidates IS NULL`, 1, f.account, taste.DailySource)
	linkImports(t, f, sameBlend)
	if page := picksOf(t, f, f.account); page.Status != "cooldown" || provider.feeds != 2 || len(provider.matches) != 2 {
		t.Fatal("overlap multiplied requests or reset quota", page, provider.matches, provider.feeds)
	}
}

func TestTasteSourcesChangeWhileMatching(t *testing.T) {
	f, provider := onlineFixture(t)
	before := profileOf(t, f, f.account, tasteReview)
	p := importsOf(t, f, f.account, replaceImport(before.Revision, "spotify", taste.Song{Artist: "Wave", Title: "Bay", Weight: 100}))
	provider.before = func() {
		provider.before = nil
		importsOf(t, f, f.account, removeImport(p.Revision, "spotify"))
	}
	tasteRequest(t, f, f.account, importsPath+"/match", map[string]any{"revision": p.Revision, "enabled": true}, 409)
	after := importsOf(t, f, f.account, nil)
	if !slices.Equal(provider.matches, []string{"Wave/Bay"}) || after.OnlineArtistCount != 0 || after.SongCount != before.Songs || after.Imports["spotify"].SongCount != 0 {
		t.Fatal("stale lookup escaped", provider.matches, after)
	}
}
