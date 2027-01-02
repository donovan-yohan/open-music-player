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

func named(kind, id, title, by string, weight int, credits ...string) Hit {
	i := Identity{Kind: kind, MBID: id, Title: title, Artist: by, ArtistMBIDs: credits}
	return Hit{Entry: Entry{Identity: i}, Record: Record{Identity: i, Weight: weight}}
}

func (h Hit) note(version string) Hit {
	h.Entry.Version, h.Record.Version = version, version
	return h
}

func (h Hit) alias(names ...string) Hit {
	h.Record.Aliases = names
	return h
}

func order(hits []Hit) (ids []string) {
	for _, h := range hits {
		ids = append(ids, h.Entry.MBID)
	}
	return ids
}

// Each list is what a listener should see first, in order.
func TestRankForListeners(t *testing.T) {
	band := named(Artist, "band", "The Lanterns", "", 40)
	hit := named(Song, "hit", "Low Tide", "The Lanterns", 90, "band")
	record := named(Album, "record", "Lantern", "The Lanterns", 60, "band")
	for _, tc := range []struct {
		name, key string
		want      []Hit
	}{
		{"a label that only tells recordings apart", "low tide", []Hit{
			named(Song, "known", "Low Tide", "The Lanterns", 120, "band").note("You’re so very far"),
			named(Song, "copy", "Low Tide", "The Lanterns", 1, "band"),
			named(Song, "stage", "Low Tide", "The Lanterns", 300, "band").note("live, 1993-07-13: Lantern Hall"),
		}},
		{"a language version", "low tide", []Hit{
			named(Song, "english", "Low Tide", "The Lanterns", 300, "band").note("English version"),
			named(Song, "swedish", "Low Tide", "The Lanterns", 30, "band").note("Swedish version"),
			named(Song, "club", "Low Tide", "The Lanterns", 500, "band").note("Hot Tub club mix"),
		}},
		{"a small act with a big song's name", "low tide", []Hit{
			hit, named(Song, "second", "Low Tide", "Second", 50, "b"), named(Song, "third", "Low Tide", "Third", 40, "c"),
			named(Artist, "duo", "Low Tide", "", 12), named(Song, "fourth", "Low Tide", "Fourth", 30, "d"),
		}},
		{"a band known by its own songs", "the lanterns", []Hit{
			named(Artist, "band", "The Lanterns", "", 4), hit, record,
			named(Song, "cover", "The Lanterns", "Somebody", 30, "x"),
		}},
		{"more of the artist before a stranger's title", "the lanterns", []Hit{
			band, hit, record,
			named(Song, "s2", "Undertow", "The Lanterns", 80, "band"), named(Song, "s3", "Gull", "The Lanterns", 70, "band"),
			named(Song, "s4", "Kelp", "The Lanterns", 60, "band"), named(Song, "s5", "Rope", "The Lanterns", 50, "band"), named(Song, "s6", "Mast", "The Lanterns", 40, "band"),
			named(Artist, "namesake", "The Lanterns", "", 3),
			named(Song, "s7", "Oar", "The Lanterns", 1, "band"), named(Song, "s7live", "Oar", "The Lanterns", 9, "band").note("live"),
			named(Song, "stranger", "The Lanterns", "Somebody", 70, "x"), named(Song, "contains", "Meet The Lanterns", "Somebody", 5, "x"),
		}},
		{"without the article", "lanterns", []Hit{band, hit, named(Song, "stranger", "Lanterns", "Somebody", 20, "x")}},
		{"a name still being typed", "the lant", []Hit{band, hit, record, named(Song, "mashup", "The Lanterns: Megamix", "DJ & The Lanterns", 0, "dj", "band")}},
		{"a cover band while typing", "low ti", []Hit{hit, named(Artist, "tribute", "Low Tide", "", 1)}},
		{"another name for the artist", "등불", []Hit{band.alias("등불"), hit, named(Song, "namesake", "등불", "누구", 1, "y")}},
		{"a romanized title", "yoru no umi", []Hit{
			named(Song, "original", "夜の海", "灯", 9, "j").alias("Yoru no Umi"), named(Song, "oneoff", "Yoru no Umi", "Someone", 1, "z"),
		}},
		{"a word in an artist's note", "pop off", []Hit{
			named(Song, "words", "Off With Pop", "Somebody", 9, "x"), named(Artist, "other", "ALT", "", 3).note("one-off pop collaboration"),
		}},
		{"a note that repeats the song's other name", "low tide", []Hit{
			hit, named(Song, "translated", "שפל", "חוף", 29, "h").alias("Low Tide").note("Low Tide - Hebrew version"),
		}},
		{"a note that shares words with an alias", "the sound of tides", []Hit{
			named(Song, "known", "The Sound of Tides", "The Lanterns", 50, "band"),
			named(Song, "soundtrack", "忍音", "下村", 5, "s").alias("The Sound of Tides").note("Game, Original Sound Version"),
		}},
		{"a title in another script", "hikari no umi", []Hit{
			named(Song, "original", "光の海", "灯", 20, "j").alias("Hikari no Umi"), named(Song, "guitar", "Hikari no Umi", "Someone", 4, "z"),
		}},
		{"an alias that is only a variant", "gull", []Hit{
			named(Song, "exact", "Gull", "The Lanterns", 125, "band"), named(Song, "plural", "Gulls", "Somebody", 255, "x").alias("Gull"),
		}},
		{"without the song's article", "sound of tides", []Hit{
			named(Song, "exact", "Sound of Tides", "Third", 6, "c"), named(Artist, "duo", "Sound of Tides", "", 3),
			named(Song, "known", "The Sound of Tides", "Second", 50, "b"), named(Song, "theirs", "Fake", "Sound of Tides", 1, "duo"),
		}},
		{"initials", "abcd", []Hit{
			named(Song, "known", "A.B.C.D.", "Second", 296, "b"), named(Artist, "act", "ABCD", "", 7), named(Song, "cover", "ABCD", "Third", 4, "c"),
		}},
		{"a title against a word of a longer credit", "paper tide", []Hit{
			named(Song, "translated", "紙の潮", "灯", 16, "j").alias("Paper Tide"), named(Song, "exact", "Paper Tide", "Second", 5, "b"),
			named(Song, "stray", "Tide", "John Hale / Paper Boat Band", 60, "jh", "pb"), named(Song, "oneoff", "Paper Tide", "Third", 1, "c"),
		}},
		{"an article isn't a name", "the gull", []Hit{
			named(Song, "exact", "The Gull", "Second", 5, "b"), named(Song, "stray", "Gull", "The Oar", 60, "o"),
		}},
		{"a lead artist without the guest", "low tide the lanterns", []Hit{
			named(Song, "duet", "Low Tide", "The Lanterns feat. Gull", 90, "band", "gull"), named(Song, "alone", "Low Tide", "The Lanterns", 4, "band"),
		}},
		{"punctuation only", "!!!", []Hit{named(Artist, "marks", "!!!", "", 11), named(Song, "words", "Hello", "!!!", 90, "x")}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			for range 2 {
				hits := slices.Clone(tc.want)
				slices.Reverse(hits)
				Rank(hits, tc.key)
				if !slices.Equal(order(hits), order(tc.want)) {
					t.Fatalf("got %v; want %v", order(hits), order(tc.want))
				}
			}
		})
	}
}

func TestLeadingMatch(t *testing.T) {
	artist := named(Artist, "iu", "IU", "", 90).alias("아이유")
	song := named(Song, "song", "Good Day", "IU", 20, "iu")
	for _, tc := range []struct {
		key, kind, want string
		hits            []Hit
	}{
		{"good day", "all", Strong, []Hit{song}},
		{"iu good day", "", Strong, []Hit{song}},
		{"good day iu", Song, Strong, []Hit{song}},
		{"good d", Song, Strong, []Hit{song}},                                            // still typing
		{"good day", Song, Strong, []Hit{named(Song, "x", "One Good Day", "B", 1, "b")}}, // together in the title
		{"iu", Song, Strong, []Hit{song}},                                                // the whole credit
		{"아이유", Song, Strong, []Hit{artist, song}},                                       // the artist's other name
		{"", Song, Strong, []Hit{song}},                                                  // one artist's list, no words
		{"day good", Song, Weak, []Hit{song}},
		{"good day live", Song, Weak, []Hit{song.note("live")}},
		{"god day", Song, Weak, []Hit{song}},
		{"아이유", Song, Weak, []Hit{artist, named(Song, "x", "Other", "Somebody", 3, "x")}},
		{"good day", Album, None, []Hit{song}},
		{"good day", "all", None, nil},
		{"", Song, None, nil},
	} {
		rows, match := Leading(tc.hits, tc.kind, tc.key)
		if match != tc.want || (len(rows) == 0) != (tc.want == None) {
			t.Errorf("%q in %q: %s with %d rows; want %s", tc.key, tc.kind, match, len(rows), tc.want)
		}
	}
}

// A song found by the artist's other name ranks as if it were credited that way.
func TestRankByTheNameTyped(t *testing.T) {
	called := func(h Hit, name string) Hit {
		h.Credit = name
		return h
	}
	want := []Hit{
		called(named(Song, "song", "Night Letter", "IU", 20, "iu"), "아이유"),
		called(named(Song, "live", "Night Letter", "IU", 30, "iu").note("live"), "아이유"),
		named(Song, "cover", "Night Letter (by 아이유)", "Somebody", 50, "x"),
	}
	hits := slices.Clone(want)
	slices.Reverse(hits)
	Rank(hits, "아이유 night letter")
	rows, match := Leading(hits, Song, "아이유 night letter")
	if !slices.Equal(order(rows), order(want)) || match != Strong {
		t.Fatalf("%s %v; want strong %v", match, order(rows), order(want))
	}
}

// A guess is never as good as what was typed, even if the words happen to fit.
func TestLeadingGradesAGuess(t *testing.T) {
	guess := func(h Hit) Hit {
		h.Guess = true
		return h
	}
	real, repeat := named(Song, "real", "Day of Good", "Act", 2, "act"), named(Song, "repeat", "Day of Good", "Act", 1, "act")
	act, song := guess(named(Artist, "iu", "Good Day", "", 90)), guess(named(Song, "song", "Good Day", "IU", 20, "iu"))
	if rows, match := Leading([]Hit{act, song}, "", "good day"); match != Weak || len(rows) != 2 {
		t.Errorf("a guess is %s", match)
	}
	rows, match := Leading([]Hit{real, repeat, act, song}, "", "good day")
	if want := []string{"real", "repeat", "iu", "song"}; match != Weak || !slices.Equal(order(rows), want) {
		t.Errorf("%s %v; want weak %v", match, order(rows), want)
	}
}

// Unmerged copies of one song go last. They're still separate recordings.
func TestLeadingListsRepeatsLast(t *testing.T) {
	a, copyA := named(Song, "a", "Creek", "Act", 9, "act"), named(Song, "copy", "CREEK", "Act", 1, "act")
	live, other := named(Song, "live", "Creek", "Act", 5, "act").note("live"), named(Song, "other", "Creek", "Cover", 1, "cover")
	first, second := named(Album, "one", "Creek", "Act", 2, "act"), named(Album, "two", "Creek", "Act", 1, "act")
	rows, _ := Leading([]Hit{a, copyA, first, second, live, other}, "all", "creek")
	if want := []string{"a", "one", "two", "live", "other", "copy"}; !slices.Equal(order(rows), want) {
		t.Fatalf("got %v; want %v", order(rows), want)
	}
	// After the artist's own name they still come before a stranger's title.
	act, about := named(Artist, "act", "Act", "", 9), named(Song, "about", "My Act", "Cover", 1, "cover")
	rows, _ = Leading([]Hit{act, a, copyA, live, about}, "", "act")
	if want := []string{"act", "a", "live", "copy", "about"}; !slices.Equal(order(rows), want) {
		t.Fatalf("got %v; want %v", order(rows), want)
	}
}
