package api

import (
	"encoding/json"
	"slices"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/storage"
	"github.com/openmusicplayer/backend/internal/taste"
)

func TestTasteListeningWithoutImports(t *testing.T) {
	f, provider := onlineFixture(t)
	seed := newRadioSeed(t, f.db, t.Context())
	artist := catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, Title: "Fixture Artist", MBID: uuid.NewString()}}
	known := catalogSong(artist.MBID, "Here")
	old := catalogSong(artist.MBID, "Older")
	old.ReleaseDate = "2001-01-01"
	fresh := catalogSong(artist.MBID, "Today")
	fresh.ReleaseDate = time.Now().UTC().AddDate(0, 0, -1).Format(time.DateOnly)
	id := seed(f.account, known.Title, known.Artist, "owned/here", 160000, 0)
	f.mustExec(`INSERT INTO play_events(user_id,track_id) VALUES($1,$2)`, f.account, id)
	check := func(source string) {
		t.Helper()
		p := picksOf(t, f, f.account)
		if !catalog.ValidID(p.Revision) || p.Source != source || len(p.Songs) != 1 || p.Songs[0].MBID != old.MBID || len(p.Releases) != 1 || p.Releases[0].MBID != fresh.MBID || p.Releases[0].CanSave || p.Songs[0].SourceID != "" {
			t.Fatalf("%s: %+v", source, p)
		}
	}
	if p := picksOf(t, f, f.account); p.Status != "no_catalog" || !catalog.ValidID(p.Revision) {
		t.Fatal(p)
	}
	f.router.catalog.MetadataIndex = tasteIndex(t, time.Now().UTC(), artist, known, old, fresh)
	check("index")
	f.importRows(0, 1, known, old, fresh)
	check("catalog")
	f.router.radioHandlers = NewRadioHandlers(db.NewLibraryRepository(f.db), starterProbe(func(key string) (*storage.ObjectInfo, error) { return &storage.ObjectInfo{Size: 25}, nil }))
	var reply struct{ Tracks []starterTrack }
	if err := json.Unmarshal(tasteRequest(t, f, f.account, startersPath, nil, 200), &reply); err != nil || len(reply.Tracks) != 1 || reply.Tracks[0].ID != id {
		t.Fatal(reply, err)
	}
	if p := importsOf(t, f, f.account, nil); p.Revision != "none" || p.SongCount != 0 || p.CanMatch || len(provider.matches)+provider.feeds != 0 {
		t.Fatal(p)
	}
	f.count("taste_profiles", 0)
	// An unrelated play keeps the profile nonempty while a probe loses
	// its only positive signal. Neither import revision nor membership changes.
	other := seed(f.account, "Other", "Elsewhere", "owned/other", 120000, 0)
	f.router.radioHandlers = NewRadioHandlers(db.NewLibraryRepository(f.db), starterProbe(func(key string) (*storage.ObjectInfo, error) {
		if _, err := f.db.ExecContext(t.Context(), `INSERT INTO play_events(user_id,track_id) SELECT $1,$2 FROM generate_series(1,512)`, f.account, other); err != nil {
			return nil, err
		}
		return &storage.ObjectInfo{Size: 25}, nil
	}))
	if err := json.Unmarshal(tasteRequest(t, f, f.account, startersPath, nil, 200), &reply); err != nil || len(reply.Tracks) != 0 {
		t.Fatal(reply, err)
	}
	f.mustExec(`DELETE FROM user_library WHERE user_id=$1 AND track_id=$2`, f.account, other)
	f.mustExec(`DELETE FROM user_library WHERE user_id=$1 AND track_id=$2`, f.account, id)
	if p := picksOf(t, f, f.account); p.Status != "no_profile" || p.Revision != "none" {
		t.Fatal(p)
	}
	f.count("play_events", 513)
}

func TestTasteListeningProjection(t *testing.T) {
	f, provider := onlineFixture(t)
	seed := newRadioSeed(t, f.db, t.Context())
	played := seed(f.account, "Blue", "Sky", "owned/blue", 120000, 0)
	liked := seed(f.account, "Gold", "River", "owned/gold", 120000, 0)
	skipped := seed(f.account, "Past", "Dusk", "owned/past", 120000, 0)
	foreign := seed(f.other, "Hidden", "Other", "other/hidden", 120000, 0)
	blank := seed(f.account, " ", "Blank", "owned/blank", 120000, 0)
	f.mustExec(`INSERT INTO play_events(user_id,track_id,skipped) VALUES ($1,$2,false),($1,$3,true),($1,$4,false),($1,$5,false),($6,$3,false)`, f.account, played, skipped, foreign, blank, f.other)
	f.mustExec(`INSERT INTO track_favorites(user_id,track_id) VALUES ($1,$2),($3,$4)`, f.account, liked, f.other, skipped)
	read := func(n int) taste.Profile {
		t.Helper()
		p, err := f.repo.ListeningTaste(t.Context(), f.account)
		if err != nil || len(p.Songs) != n {
			t.Fatal(err, p)
		}
		return p
	}
	before := read(2).Index()
	first := before.Affinity("Sky", "Blue")
	if first == 0 || before.Affinity("River", "Gold") <= first {
		t.Fatal(before)
	}
	f.mustExec(`INSERT INTO play_events(user_id,track_id) VALUES ($1,$2)`, f.account, played)
	more := read(2).Index().Affinity("Sky", "Blue")
	f.mustExec(`INSERT INTO play_events(user_id,track_id,skipped) SELECT $1,$2,true FROM generate_series(1,4)`, f.account, played)
	if after := read(2).Index().Affinity("Sky", "Blue"); more <= first || after >= more || after <= 0 {
		t.Fatal(first, more, after)
	}
	yt := taste.Song{Artist: "Wave", Title: "Here", Weight: 35}
	sp := taste.Song{Artist: "Duplicate", Title: "Name", Weight: 10}
	one := importsOf(t, f, f.account, replaceImport("none", "youtube", yt))
	two := importsOf(t, f, f.account, replaceImport(one.Revision, "spotify", sp))
	p := read(4)
	if p.Revision != two.Revision || !slices.Equal(two.Samples, []taste.Song{yt, sp}) || !p.Index().Known("Wave", "Here") || !p.Index().Known("Duplicate", "Name") {
		t.Fatal(p, two)
	}
	on := linkImports(t, f, two)
	if !slices.Equal(provider.matches, []string{"Wave/Here", "Duplicate/Name"}) || on.OnlineArtistCount != 1 {
		t.Fatal(provider.matches, on)
	}
	off := importsOf(t, f, f.account, removeImport(on.Revision, "spotify"))
	if read(3).Index().Known("Duplicate", "Name") || off.OnlineArtistCount != 0 {
		t.Fatal(off)
	}
	empty := importsOf(t, f, f.account, removeImport(off.Revision, "youtube"))
	if read(2).Revision != empty.Revision || empty.SongCount != 0 {
		t.Fatal(empty)
	}
	// A weaker duplicate is still reviewed and editable, never doubled.
	duplicate := taste.Song{Artist: "river", Title: "GOLD", Weight: 1}
	receipt := importsOf(t, f, f.account, replaceImport(empty.Revision, "spotify", duplicate))
	if !slices.Equal(receipt.Samples, []taste.Song{duplicate}) || read(2).Index().Affinity("River", "Gold") != before.Affinity("River", "Gold") {
		t.Fatal(receipt)
	}
	f.mustExec(`DELETE FROM track_favorites WHERE user_id=$1 AND track_id=$2`, f.account, liked)
	// Removing a favorite leaves a weaker save. Removing the save then
	// reveals the reviewed minimum without altering the import itself.
	if got := read(2).Index().Affinity("River", "Gold"); got <= 1 || got >= first {
		t.Fatal(got)
	}
	f.mustExec(`DELETE FROM user_library WHERE user_id=$1 AND track_id=$2`, f.account, liked)
	if got := read(2).Index().Affinity("River", "Gold"); got != 1 {
		t.Fatal(got)
	}
	f.count("play_events", 10)
	f.count("track_favorites", 1)
}
