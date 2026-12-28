package catalog

import (
	"slices"
	"testing"
)

func TestRankTitleCreditAndEdition(t *testing.T) {
	hit := func(id, kind, title, by, note string, refs int) Hit {
		identity := Identity{MBID: id, Kind: kind, Title: title, Artist: by, Version: note}
		return Hit{Record: Record{Identity: identity, Weight: refs}, Entry: Entry{Identity: identity}}
	}
	album := hit("collection", Album, "Glass House", "The Windows", "", 18)
	studio := hit("recording", Song, "Glass House", "The Windows", "album version", 15)
	albumCut := hit("alternative", Song, "Glass House", "The Windows", "", 3)
	medley := hit("medley", Song, "Windows medley: Glass House / Wake Up", "The Windows", "", 2)
	bootleg := hit("live", Song, "Glass House", "The Windows", "live at the festival", 900)
	bootleg.Entry.TrackID = 41
	demo := hit("demo", Song, "Wake Up", "The Windows", "unreleased Glass House demo", 100)
	mix := hit("mix", Song, "Glass House", "The Windows", "part of a DJ mix from The City", 200)
	for _, tt := range []struct {
		q      string
		want   Hit
		others []Hit
	}{
		{"the wind", hit("act", Artist, "The Windows", "", "", 3), []Hit{
			hit("ep", Album, "The Windows EP", "The Windows", "", 50),
			hit("song", Song, "The Wind Rises", "The Windows", "", 60),
		}},
		{"the windows glass", studio, []Hit{hit("wrong", Artist, "The Windows Glass Collective", "", "", 1)}},
		{"windows glass hou", studio, []Hit{bootleg, medley}},
		{"glass house win", album, []Hit{demo, medley, albumCut}},
		{"glass house windows", album, []Hit{hit("title", Song, "Glass House Medley", "The Windows", "", 130), studio}},
		{"the windows glass house", studio, []Hit{mix, albumCut, bootleg}},
		{"glass house", studio, []Hit{albumCut, bootleg}},
		{"glass house", hit("original", Song, "Glass House", "The Windows", "original 12″ version", 130), []Hit{album, studio}},
		{"glass house", hit("original", Song, "Glass House", "The Windows", "original stereo studio mix", 120), []Hit{album, studio}},
		{"glass house", studio, []Hit{hit("remix", Song, "Glass House", "The Windows", "original live version", 130)}},
		{"glass house mono", hit("mono", Song, "Glass House", "The Windows", "original mono studio mix", 3), []Hit{studio}},
		{"the windows glass house live", bootleg, []Hit{studio, mix}},
		{"glass house festival", bootleg, []Hit{studio}},
		{"glass house demo", demo, []Hit{mix}},
		{"the windows", hit("band", Artist, "The Windows", "", "rock group", 138), []Hit{hit("other", Artist, "The Windows", "", "", 1), hit("debut", Album, "The Windows", "The Windows", "", 180)}},
	} {
		hits := append(tt.others, tt.want)
		Rank(hits, tt.q)
		if hits[0].Entry.MBID != tt.want.Entry.MBID {
			t.Errorf("%q: first %s, want %s", tt.q, hits[0].Entry.MBID, tt.want.Entry.MBID)
		}
	}
}

func TestRankWhenNamesAndCreditsOverlap(t *testing.T) {
	makeHit := func(kind, id, name, by string, reach int, aliases ...string) Hit {
		identity := Identity{Kind: kind, MBID: id, Title: name, Artist: by}
		return Hit{Record: Record{Identity: identity, Weight: reach, Aliases: aliases}, Entry: Entry{Identity: identity}}
	}
	original := makeHit(Song, "original", "Valley Lights", "The Evergreen Trio", 38)
	attributed := makeHit(Song, "tribute", "Valley Lights (The Evergreen Trio)", "Night Club", 2)
	alias := makeHit(Song, "translation", "Vale (Valle)", "Kia", 53, "Valle", "谷")
	for _, tc := range []struct {
		query string
		want  Hit
		other Hit
	}{
		{"valley lights", original, makeHit(Artist, "namesake", "Valley Lights", "", 1)},
		{"valley lights", makeHit(Artist, "band", "Valley Lights", "", 28), original},
		{"valley lights the evergreen trio", original, attributed},
		{"evergreen trio valley lights", original, makeHit(Artist, "cover", "Evergreen Trio Valley Lights", "", 1)},
		{"evergreen valley lights", original, makeHit(Album, "ep", "Evergreen Valley Lights", "", 2)},
		{"the evergreen trio valley li", original, makeHit(Album, "inverse", "The Evergreen Trio", "Valley Lights", 1)},
		{"valle kia", alias, makeHit(Song, "similar", "Valle", "Kiara", 5)},
		{"kia 谷", alias, makeHit(Song, "alternate", "谷", "Kia", 2)},
		{"evergreen t", makeHit(Artist, "typing", "Evergreen Trails", "", 4), makeHit(Song, "embedded", "Evergreen", "Taylor", 45)},
		{"porter r", makeHit(Artist, "partial", "Porter River", "", 20), makeHit(Song, "unrelated", "Porterville", "Town Residents", 30)},
	} {
		t.Run(tc.query, func(t *testing.T) {
			for _, hits := range [][]Hit{{tc.want, tc.other}, {tc.other, tc.want}} {
				Rank(hits, tc.query)
				if hits[0].Entry.MBID != tc.want.Entry.MBID {
					t.Fatalf("first %s; want %s", hits[0].Entry.MBID, tc.want.Entry.MBID)
				}
			}
		})
	}
}

func TestRankTitleTrackVersusItsOwnCollection(t *testing.T) {
	makeHit := func(kind, id string, refs int) Hit {
		i := Identity{Kind: kind, MBID: id, Title: "Frost", Artist: "Valley", ArtistMBIDs: []string{"act"}}
		return Hit{Entry: Entry{Identity: i}, Record: Record{Identity: i, Weight: refs}}
	}
	for _, tc := range []struct {
		label                string
		issues, copies       int
		parent, artist, note string
		owned                bool
		want                 string
	}{
		{"title track", 20, 21, "group", "act", "", false, Album},
		{"same reach", 20, 20, "group", "act", "", false, Album},
		{"breakout single", 20, 60, "group", "act", "", false, Song},
		{"kept song", 20, 21, "group", "act", "", true, Song},
		{"different group", 20, 21, "other", "act", "", false, Song},
		{"namesake", 20, 21, "group", "other", "", false, Song},
		{"no evidence", 0, 0, "group", "act", "", false, Song},
		{"requested version", 20, 21, "group", "act", "live", false, Song},
	} {
		t.Run(tc.label, func(t *testing.T) {
			song, album := makeHit(Song, "cut", tc.copies), makeHit(Album, "group", tc.issues)
			song.Entry.AlbumMBID, song.Entry.Version = tc.parent, tc.note
			song.Entry.ArtistMBIDs = []string{tc.artist}
			if tc.owned {
				song.Entry.TrackID = 8
			}
			query := "valley frost"
			if tc.note != "" {
				query += " " + tc.note
			}
			for _, hits := range [][]Hit{{album, song}, {song, album}} {
				Rank(hits, query)
				if hits[0].Entry.Kind != tc.want || hits[0].Entry.Kind == hits[1].Entry.Kind {
					t.Errorf("got %s followed by %s; want %s first", hits[0].Entry.Kind, hits[1].Entry.Kind, tc.want)
				}
			}
		})
	}
}

func TestArtistResultIncludesItsOwnSongAndAlbum(t *testing.T) {
	hit := func(kind, id, title string, reach int, credits ...string) Hit {
		i := Identity{Kind: kind, MBID: id, Title: title, ArtistMBIDs: credits}
		if len(credits) > 0 {
			i.Artist = "Mirror Room"
		}
		return Hit{Entry: Entry{Identity: i}, Record: Record{Identity: i, Weight: reach}}
	}
	live := hit(Song, "live", "First Light", 40, "band")
	live.Entry.Version = "live at city hall"
	for _, reversed := range []bool{false, true} {
		hits := []Hit{
			hit(Artist, "band", "Mirror Room", 50), hit(Artist, "namesake", "Mirror Room", 3),
			hit(Song, "unrelated", "Mirror Room", 90, "namesake"),
			hit(Song, "guest", "Mirror Room Remix", 80, "dj", "band"),
			hit(Song, "cut", "First Light", 20, "band"), hit(Song, "rarity", "Mirror Room Special", 1, "band"), live,
			hit(Album, "ep", "Mirror Room EP", 1, "band"), hit(Album, "collection", "Herons", 15, "band"),
		}
		if reversed {
			slices.Reverse(hits)
		}
		Rank(hits, "mirror room")
		seen := map[string]bool{}
		for _, h := range hits {
			seen[h.Entry.MBID] = true
		}
		if len(seen) != len(hits) || hits[0].Entry.MBID != "band" || hits[1].Entry.MBID != "cut" || hits[2].Entry.MBID != "collection" {
			t.Fatalf("artist preview: %v / %v / %v, distinct %d", hits[0].Entry.MBID, hits[1].Entry.MBID, hits[2].Entry.MBID, len(seen))
		}
	}
}
