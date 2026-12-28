package db

import (
	"bytes"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
)

func TestCatalogSearchIntent(t *testing.T) {
	database, ctx := newGuardedTestDB(t, "set OMP_POSTGRES_TEST_DSN for catalog tests", `TRUNCATE catalog_publication,catalog_entries,users,tracks CASCADE`)
	owner := seedPlaylistUser(t, database, "catalog-a@example.test")
	other := seedPlaylistUser(t, database, "catalog-b@example.test")
	artist := catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, MBID: "4ae36ade-1798-48c4-b06b-cc68b7d3d83f", Title: "Porter Robinson"}}
	album := catalog.Record{Identity: catalog.Identity{Kind: catalog.Album, MBID: "e2cc165d-b935-4e7c-8728-77cf01ab21ed", Title: "Nurture", Artist: artist.Title, ArtistMBIDs: []string{artist.MBID}, ReleaseDate: "2021-04-23"}}
	studio := catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: "007cefd7-58f5-434a-b772-6e8365f37cd7", Title: "Something Comforting", Artist: artist.Title, ArtistMBIDs: []string{artist.MBID}, Album: "Nurture", AlbumMBID: album.MBID, DurationMS: 281933}, AlbumMBIDs: []string{album.MBID, uuid.NewString()}}
	live := studio
	live.MBID = uuid.NewString()
	live.Album = ""
	live.AlbumMBID = ""
	live.AlbumMBIDs = nil
	live.Version = "live, Second Sky 2022"
	live.Weight = 1000
	alias := catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, MBID: uuid.NewString(), Title: "Björk"}, Aliases: []string{"Björk Guðmundsdóttir"}}
	jp := catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, MBID: uuid.NewString(), Title: "ヨルシカ"}}
	exact := catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, MBID: uuid.NewString(), Title: "Black Sabbath"}}
	also := catalog.Record{Identity: catalog.Identity{Kind: catalog.Album, MBID: uuid.NewString(), Title: exact.Title, Artist: exact.Title}}
	third := also
	third.Kind = catalog.Song
	third.MBID = uuid.NewString()
	tomorrow := album
	tomorrow.MBID = uuid.NewString()
	tomorrow.ReleaseDate = "2026-12-29"
	tomorrow.Title = "Later"
	unknown := tomorrow
	unknown.MBID = uuid.NewString()
	unknown.ReleaseDate = "2026-12"
	repo := NewCatalogRepository(database)
	feed := catalogtest.Feed(0, 2, artist, album, studio, live, alias, jp, exact, also, third, tomorrow, unknown)
	if _, err := repo.Import(ctx, bytes.NewReader(feed), 0); err != nil {
		t.Fatal(err)
	}
	var trackID int64
	if err := database.QueryRow(`INSERT INTO tracks(identity_hash,title,mb_recording_id,mb_verified) VALUES('identity1','personal name',$1,true) RETURNING id`, live.MBID).Scan(&trackID); err != nil {
		t.Fatal(err)
	}
	if _, err := database.Exec(`INSERT INTO user_library(user_id,track_id) VALUES($1,$2)`, owner, trackID); err != nil {
		t.Fatal(err)
	}
	for _, tt := range []struct {
		query string
		want  catalog.Record
	}{
		{"porter robinson", artist}, {"nurture porter", album}, {"porter something comf", studio}, {"something comforting second sky", live}, {"something comforting", studio},
		{"black sabbath", exact}, {"bjork", alias}, {"guðmunds", alias}, {"yorushika", jp}, {"ヨル", jp}, {"p", artist}, {"ＰＯＲＴＥＲ", artist},
	} {
		t.Run(tt.query, func(t *testing.T) {
			p, err := repo.Search(ctx, owner, catalog.Search{Text: tt.query, Limit: 5}, time.Now())
			if err != nil || len(p.Results) == 0 || p.Results[0].MBID != tt.want.MBID || p.Sequence != 2 {
				t.Fatalf("%s: got %+v, %v; wanted %s", tt.query, p, err, tt.want.MBID)
			}
		})
	}
	query := catalog.Search{Text: "something comforting", Limit: 10}
	ab, err := repo.Search(ctx, owner, query, time.Now())
	if err != nil || len(ab.Results) != 2 || ab.Results[1].TrackID != trackID {
		t.Fatal(ab, err)
	}
	if b, err := repo.Search(ctx, other, query, time.Now()); err != nil || len(b.Results) != 2 || b.Results[1].TrackID != 0 {
		t.Fatal("private projection leaked", b, err)
	}
	if p, err := repo.Search(ctx, owner, catalog.Search{Text: "Black Sabbath", Kind: catalog.Album, Limit: 1}, time.Now()); err != nil || len(p.Results) != 1 || p.Results[0].Kind != catalog.Album || p.HasMore {
		t.Fatal("type filter", p, err)
	}
	if p, err := repo.Search(ctx, owner, catalog.Search{Text: "black sabbath", Limit: 1, Offset: 1}, time.Now()); err != nil || len(p.Results) != 1 || p.Results[0].MBID == exact.MBID || !p.HasMore {
		t.Fatal("pagination", p, err)
	}
	for _, id := range studio.AlbumMBIDs {
		p, err := repo.Search(ctx, owner, catalog.Search{AlbumMBID: id, Limit: 10}, time.Now())
		if err != nil || len(p.Results) != 1 || p.Results[0].MBID != studio.MBID {
			t.Fatal("album track identity", p, err)
		}
	}
	if p, err := repo.Search(ctx, owner, catalog.Search{ArtistMBID: artist.MBID, Kind: catalog.Song, Limit: 10}, time.Now()); err != nil || len(p.Results) != 2 {
		t.Fatal("artist songs", p, err)
	}
	for day, want := range map[int]string{28: album.MBID, 29: tomorrow.MBID} {
		p, err := repo.Search(ctx, owner, catalog.Search{Releases: true, Limit: 10}, time.Date(2026, 12, day, 0, 0, 0, 0, time.UTC))
		if err != nil || len(p.Results) == 0 || p.Results[0].MBID != want {
			t.Fatalf("release day %d: %+v %v", day, p, err)
		}
	}
	if database.TrigramEnabled {
		if p, err := repo.Search(ctx, owner, catalog.Search{Text: "balck sabbath", Limit: 1}, time.Now()); err != nil || len(p.Results) != 1 || p.Results[0].MBID != exact.MBID {
			t.Fatal("a typo on a self-titled artist selected an album or song instead", p, err)
		}
		if p, err := repo.Search(ctx, owner, catalog.Search{Text: "Portre Robinson", Limit: 5}, time.Now()); err != nil || len(p.Results) == 0 || p.Results[0].MBID != artist.MBID {
			t.Fatal("typo recovery", p, err)
		}
	}
	database.TrigramEnabled = false
	if p, err := repo.Search(ctx, owner, catalog.Search{Text: "absent from this index", Limit: 5}, time.Now()); err != nil || p.Results == nil || len(p.Results) != 0 {
		t.Fatal("offline exact index did not return empty list", p, err)
	}
}

func TestCatalogFindsSparseCandidatesWithoutLosingFilters(t *testing.T) {
	database, ctx := newGuardedTestDB(t, "set OMP_POSTGRES_TEST_DSN for catalog tests", `TRUNCATE catalog_publication,catalog_entries,users,tracks CASCADE`)
	owner := seedPlaylistUser(t, database, "candidate-test@example.test")
	repo := NewCatalogRepository(database)
	act := catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, MBID: uuid.NewString(), Title: "Spring Assembly"}, Aliases: []string{"春会"}}
	other := catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, MBID: uuid.NewString(), Title: "Spirited River"}, Weight: 120}
	cut := catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: uuid.NewString(), Title: "Midnight Sketch", Artist: act.Title, ArtistMBIDs: []string{act.MBID}}, Weight: 1}
	jp := catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: uuid.NewString(), Title: "アオイヒカリ", Artist: "ヨルシカ"}}
	many := []catalog.Record{act, other, cut, jp}
	for range 450 {
		// High-weight copies that match only the long word or the wrong credit
		// must not spend the candidate limit before the short word is checked.
		many = append(many, catalog.Record{Identity: catalog.Identity{
			Kind: catalog.Song, MBID: uuid.NewString(), Title: "Different Midnight", Artist: other.Title, ArtistMBIDs: []string{other.MBID},
		}, Weight: 11})
	}
	if _, err := repo.Import(ctx, bytes.NewReader(catalogtest.Feed(0, 3, many...)), 0); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		q, kind, artist, want string
	}{
		{"春会", "", "", act.MBID},
		{"midnight sk", "", "", cut.MBID},
		{"midnight", catalog.Song, act.MBID, cut.MBID},
		{"midnight sk", catalog.Song, other.MBID, ""},
		{"midnight sk", catalog.Artist, "", ""},
		{"aoi hikari yorushika", "", "", jp.MBID},
		{"spirted river", "", "", other.MBID},
		{"several wholly unrelated midnight words", "", "", ""},
	} {
		t.Run(tc.q+"/"+tc.kind+"/"+tc.artist, func(t *testing.T) {
			if tc.q == "spirted river" && !database.TrigramEnabled {
				t.Skip("requires pg_trgm")
			}
			p, err := repo.Search(ctx, owner, catalog.Search{Text: tc.q, Kind: tc.kind, ArtistMBID: tc.artist, Limit: 1}, time.Now())
			if err != nil || tc.want == "" && len(p.Results) != 0 || tc.want != "" && (len(p.Results) != 1 || p.Results[0].MBID != tc.want) {
				t.Fatalf("want %q, got %+v, %v", tc.want, p.Results, err)
			}
		})
	}
	// A title transposition or an extra keystroke still has an indexed,
	// deterministic answer without pg_trgm, even for a one-off artist.
	database.TrigramEnabled = false
	for _, q := range []string{"srping assembly", "spring asssembly"} {
		p, err := repo.Search(ctx, owner, catalog.Search{Text: q, Limit: 2}, time.Now())
		if err != nil || len(p.Results) != 1 || p.Results[0].MBID != act.MBID || p.HasMore {
			t.Errorf("%q: incorrect recovery %+v, %v", q, p, err)
		}
	}
}
