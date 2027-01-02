package metadataindex_test

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"
	"testing"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/metadataindex"
)

func id(kind string, n int) string {
	return fmt.Sprintf("%s0000000-0000-4000-8000-%012d", map[string]string{"artist": "a", "album": "b", "song": "c"}[kind], n)
}

func row(kind string, n int, title, by string, weight int, credits ...string) catalog.Record {
	return catalog.Record{Identity: catalog.Identity{Kind: kind, MBID: id(kind, n), Title: title, Artist: by, ArtistMBIDs: credits}, Weight: weight}
}

func musicRows() []catalog.Record {
	lanterns, namesake := id("artist", 1), id("artist", 2)
	return []catalog.Record{
		row("artist", 1, "The Lanterns", "", 30), row("artist", 2, "The Lanterns", "", 1), row("artist", 3, "Low Tide", "", 4),
		row("album", 1, "Lantern Road", "The Lanterns", 40, lanterns), row("album", 2, "Lantern Rose", "Somebody", 2, id("artist", 9)),
		row("song", 1, "Low Tide", "The Lanterns", 80, lanterns), row("song", 2, "Undertow", "The Lanterns & Guest", 50, id("artist", 8), lanterns),
		row("song", 3, "Low Tide", "The Lanterns", 5, namesake), row("song", 4, "Lantern Road", "The Lanterns", 9, lanterns),
		row("song", 5, "!!!", "Marks", 3, id("artist", 7)),
		row("song", 6, "Why no Lantersn here", "Somebody", 1, id("artist", 9)),
	}
}

func TestMusicAcrossKinds(t *testing.T) {
	_, idx := snapshot(t, musicRows())
	for _, tc := range []struct {
		kind, text, match string
		first             []string
	}{
		{"all", "low tide", "strong", []string{id("song", 1)}},
		{"", "The Lanterns", "strong", []string{id("artist", 1), id("song", 1), id("album", 1)}},
		{"song", "the lanterns", "strong", []string{id("song", 1), id("song", 4)}},
		{"album", "lanterns", "strong", []string{id("album", 1)}},
		{"artist", "lanterns", "strong", []string{id("artist", 1), id("artist", 2)}},
		{"all", "lantern road lanterns", "strong", []string{id("album", 1), id("song", 4)}},
		{"all", "lantern ro", "strong", []string{id("album", 1)}},     // the start of a title
		{"all", "lanterns und", "strong", []string{id("song", 2)}},    // a credit and the start of a title
		{"all", "lant", "strong", []string{id("artist", 1)}},          // inside a name
		{"song", "the lant", "strong", []string{id("song", 1)}},       // songs of a half-typed name
		{"all", "lanetrns", "weak", []string{id("artist", 1)}},        // one slip
		{"all", "lantersn", "weak", []string{id("artist", 1)}},        // also when one odd title has the slip
		{"song", "lantern raod", "weak", []string{id("song", 4)}},     // in a title
		{"all", "tide lanterns low", "weak", []string{id("song", 1)}}, // scattered words
		{"all", "!!!", "strong", []string{id("song", 5)}},             // no words at all
		{"all", `low" OR "swundertow`, "none", nil},                   // data, not syntax
		{"all", "lanterns official video", "none", nil},               // an upload's title
		{"all", strings.Repeat("o ", 80)[:159], "none", nil},          // 160 characters is a valid search
		{"all", strings.Repeat("\U0001f3b5", 160), "none", nil},       // at any width
	} {
		found, err := idx.Music(t.Context(), catalog.Search{Kind: tc.kind, Text: tc.text, Limit: 20})
		var got []string
		for _, r := range found.Results {
			got = append(got, r.MBID)
			if tc.kind != "" && tc.kind != "all" && r.Kind != tc.kind {
				t.Errorf("%s %q returned a %s", tc.kind, tc.text, r.Kind)
			}
		}
		if err != nil || found.Match != tc.match || len(got) < len(tc.first) || !slices.Equal(got[:len(tc.first)], tc.first) || (tc.match == "none") != (len(got) == 0) {
			t.Errorf("%s %.40q: %s %v, %v; want %s %v", tc.kind, tc.text, found.Match, got, err, tc.match, tc.first)
		}
	}
	for _, bad := range []catalog.Search{
		{Limit: 20}, {Text: "a", Limit: 51}, {Text: "a", Limit: 1, Offset: 201}, {Text: strings.Repeat("a", 161), Limit: 1}, {Text: "a\x00b", Limit: 1},
		{Text: "a", Limit: 1, Kind: "upload"}, {Text: "a", Limit: 1, ArtistMBID: id("artist", 1)}, {Limit: 1, Kind: "artist", ArtistMBID: id("artist", 1)},
		{Limit: 1, Kind: "song", ArtistMBID: "The Lanterns"}, {Limit: 1, AlbumMBID: id("album", 1)},
	} {
		if _, err := idx.Music(t.Context(), bad); !errors.Is(err, catalog.ErrInvalid) {
			t.Errorf("accepted %+v: %v", bad, err)
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := idx.Music(ctx, catalog.Search{Text: "low tide", Limit: 1}); !errors.Is(err, context.Canceled) {
		t.Fatalf("lost cancellation: %v", err)
	}
}

// called is an artist with other names.
func called(r catalog.Record, names ...string) catalog.Record {
	r.Aliases = names
	return r
}

func first(t *testing.T, idx *metadataindex.Index, kind, text string) ([]string, string) {
	t.Helper()
	found, err := idx.Music(t.Context(), catalog.Search{Kind: kind, Text: text, Limit: 20})
	if err != nil {
		t.Fatalf("%s %q: %v", kind, text, err)
	}
	var got []string
	for _, r := range found.Results {
		got = append(got, r.MBID)
	}
	return got, found.Match
}

// A song's words don't include its artist's other names.
func TestMusicByAnotherNameAndTitle(t *testing.T) {
	iu, hikaru, band, duo := id("artist", 1), id("artist", 2), id("artist", 3), id("artist", 4)
	note := func(r catalog.Record, version string) catalog.Record {
		r.Version = version
		return r
	}
	_, idx := snapshot(t, []catalog.Record{
		called(row("artist", 1, "IU", "", 30), "아이유", "Lee, Ji-eun"), called(row("artist", 2, "灯ひかる", "", 40), "Akari Hikaru", "Akari"),
		row("artist", 3, "The Night Letter", "", 3), called(row("artist", 4, "Duo", "", 1), "아이유"),
		row("song", 1, "밤편지", "IU", 20, iu), row("album", 1, "밤편지", "IU", 9, iu), row("song", 2, "좋은 날", "IU", 25, iu), row("song", 3, "밤편지", "누구", 50, id("artist", 9)),
		row("song", 4, "First Light", "灯ひかる", 21, hikaru), row("album", 4, "First Light", "灯ひかる", 12, hikaru),
		note(row("song", 5, "First Light", "灯ひかる", 30, hikaru), "live"), row("song", 6, "First Light (by Akari Hikaru)", "Somebody", 60, id("artist", 9)),
		row("song", 7, "Duet", "Somebody & 灯ひかる", 5, id("artist", 9), hikaru), row("song", 8, "Duet", "Somebody", 90, id("artist", 9)),
		row("song", 12, "밤편지 (Oar remix)", "아이유 x Oar", 1, id("artist", 8)), row("song", 13, "First Light (Oar remix)", "Akari Hikaru", 2, id("artist", 8)),
		row("song", 9, "아이유 좋은 날", "누구", 1, id("artist", 9)), row("song", 10, "Hello", "Duo", 4, duo), row("song", 11, "Hello", "The Night Letter", 9, band),
	})
	for _, tc := range []struct {
		kind, text, match string
		want              []string
	}{
		{"all", "아이유 밤편지", "strong", []string{id("song", 1), id("album", 1), id("song", 12)}}, // before a remix that is credited that way
		{"all", "밤편지 아이유", "strong", []string{id("song", 1), id("album", 1), id("song", 12)}},
		{"album", "아이유 밤편지", "strong", []string{id("album", 1)}},
		{"song", "lee ji eun 밤편지", "strong", []string{id("song", 1)}},
		{"all", "아이유 밤편", "strong", []string{id("song", 1), id("album", 1), id("song", 12)}},                                                 // still typing
		{"all", "akari hikaru first light", "strong", []string{id("song", 4), id("album", 4), id("song", 13), id("song", 5), id("song", 6)}}, // before a title that only mentions them
		{"all", "first light akari", "strong", []string{id("song", 4), id("album", 4), id("song", 13), id("song", 5), id("song", 6)}},
		{"all", "duet akari", "strong", []string{id("song", 7)}},              // a guest
		{"all", "아이유 좋은 날", "strong", []string{id("song", 9), id("song", 2)}}, // the whole title comes first, however rare
		{"all", "아이유 hello", "strong", []string{id("song", 10)}},              // whoever of that name has the song
		{"all", "아이유 first light", "none", nil},                               // not theirs
		{"all", "아이유 밤편지 official video", "none", nil},                        // an upload's title
		{"artist", "아이유 밤편지", "none", nil},                                    // as for "iu 밤편지"
	} {
		if got, match := first(t, idx, tc.kind, tc.text); match != tc.match || !slices.Equal(got, tc.want) {
			t.Errorf("%s %q: %s %v; want %s %v", tc.kind, tc.text, match, got, tc.match, tc.want)
		}
	}
}

// A search that finds no artist may be one letter away from a well-known one.
func TestMusicGuessesAMisspeltArtist(t *testing.T) {
	marlow, tides, hikaru, twin, twain := id("artist", 1), id("artist", 2), id("artist", 3), id("artist", 4), id("artist", 5)
	_, idx := snapshot(t, []catalog.Record{
		row("artist", 1, "Billie Marlow", "", 56), row("artist", 2, "The Tides", "", 6), called(row("artist", 3, "灯ひかる", "", 40), "Akari Hikaru"),
		row("artist", 4, "Twain Oak", "", 9), row("artist", 5, "Twine Oak", "", 9), row("artist", 6, "Billie", "", 900), row("artist", 7, "Ode", "", 30), row("artist", 8, "Tidus", "", 90),
		row("song", 1, "Bad Habit", "Billie Marlow", 40, marlow), row("album", 1, "Gull", "Billie Marlow", 30, marlow), row("song", 2, "Kelp", "Billie Marlow", 20, marlow),
		row("song", 3, "Lantern", "The Tides", 90, tides), row("song", 4, "First Light", "灯ひかる", 21, hikaru), row("song", 5, "Undertow", "Tidus", 2, id("artist", 8)),
		row("song", 6, "Rope", "Twain Oak", 30, twin), row("song", 7, "Mast", "Twine Oak", 29, twain), row("song", 8, "Ode", "Ode", 30, id("artist", 7)),
		row("song", 9, "Wake (Marlw remix)", "Somebody & Billie", 2, id("artist", 9)), row("album", 9, "Bilie Marlo", "Somebody", 1, id("artist", 9)),
		row("song", 10, "Kelp", "Billie", 500, id("artist", 6)),
		row("artist", 12, "Seagull", "", 20), row("song", 13, "Sail", "Seagull", 4, id("artist", 12)),
		row("artist", 10, "Gullwing", "", 70), row("artist", 11, "Gullwing", "", 5), row("song", 11, "Oar", "Gullwing", 4, id("artist", 10)), row("song", 12, "Mist", "Gullwing", 60, id("artist", 11)),
	})
	for _, tc := range []struct {
		kind, text, match string
		want              []string
	}{
		{"all", "billie marlo", "strong", nil}, // unfinished, not misspelled
		{"all", "billie marloww", "weak", []string{id("artist", 1), id("song", 1), id("album", 1), id("song", 2)}},               // one letter too many
		{"all", "bilie marlow", "weak", []string{id("artist", 1), id("song", 1), id("album", 1), id("song", 2), id("album", 9)}}, // too few
		{"all", "billie narlow", "weak", []string{id("artist", 1), id("song", 1), id("album", 1), id("song", 2)}},                // another one
		{"all", "billie malrow", "weak", []string{id("artist", 1), id("song", 1), id("album", 1), id("song", 2)}},                // swapped
		{"song", "bilie marlow", "weak", []string{id("song", 1), id("song", 2)}},
		{"artist", "bilie marlow", "weak", []string{id("artist", 1)}},
		{"all", "billie marlw", "weak", []string{id("song", 9), id("artist", 1), id("song", 1), id("album", 1), id("song", 2)}}, // after what was typed
		{"all", "tidds", "weak", []string{id("artist", 2), id("song", 3)}},                                                      // known for its songs, not its credits
		{"all", "the tidds", "weak", []string{id("artist", 2), id("song", 3)}},
		{"all", "akari hikru", "weak", []string{id("artist", 3), id("song", 4)}}, // in a name nobody is credited with
		{"all", "gulwing", "weak", []string{id("artist", 11), id("song", 12)}},   // the better known of two
		{"all", "seagyll", "none", nil},                                   // a small act, and the word is a word
		{"all", "seagyll sail", "weak", []string{id("song", 13)}},         // but a title of theirs settles it
		{"all", "twin oak", "none", nil},                                  // either of two
		{"all", "billlie marloww", "none", nil},                           // two slips
		{"all", "odee", "weak", []string{id("artist", 7), id("song", 8)}}, // found as a title, as before
		{"all", "odx", "none", nil},                                       // too short to guess
		{"all", "billie marloww kelp", "weak", []string{id("song", 2)}},   // and a title
		{"all", "kelp billie marloww", "weak", []string{id("song", 2)}},
		{"all", "first light akari hikru", "weak", []string{id("song", 4)}},
		{"album", "billie marloww gull", "weak", []string{id("album", 1)}},
		{"all", "billie marloww rope", "none", nil},               // not their title
		{"all", "billlie kelp", "weak", []string{id("song", 10)}}, // a single name
		{"artist", "billie marloww kelp", "none", nil},
	} {
		got, match := first(t, idx, tc.kind, tc.text)
		if match != tc.match || tc.want != nil && !slices.Equal(got, tc.want) || (match == "none") != (len(got) == 0) {
			t.Errorf("%s %q: %s %v; want %s %v", tc.kind, tc.text, match, got, tc.match, tc.want)
		}
	}
}

// A row that nobody knows may only share the words with what was meant. It
// stays first, and a guess can follow it.
func TestMusicGuessesAfterAnObscureMatch(t *testing.T) {
	marlow, hollis, hollies, tern := id("artist", 1), id("artist", 2), id("artist", 3), id("artist", 4)
	_, idx := snapshot(t, []catalog.Record{
		row("artist", 1, "Billie Marlow", "", 56), row("song", 1, "Bad Habit", "Billie Marlow", 40, marlow), row("song", 2, "Kelp", "Billie Marlow", 20, marlow),
		row("song", 3, "Jam (Bilie Marlow vs Oar)", "Somebody", 1, id("artist", 9)), row("song", 4, "Kelp", "Bilie Marlow", 1, id("artist", 8)),
		row("artist", 2, "Hollis", "", 4), row("song", 5, "Lamp", "Hollis", 2, hollis), row("song", 6, "Door", "Hollis", 1, hollis), row("album", 6, "Porch", "Hollis", 1, hollis),
		row("artist", 3, "Hollies", "", 30), row("song", 7, "Bus", "Hollies", 50, hollies),
		row("artist", 4, "Terns", "", 9), row("song", 8, "Cliff", "Terns", 6, tern), row("artist", 5, "Terns", "", 30), row("artist", 6, "Terne", "", 90), row("song", 9, "Roof", "Terne", 90, id("artist", 6)),
		row("artist", 12, "Sig Oar", "", 1), row("song", 14, "Lamp", "Sig Oar", 1, id("artist", 12)), row("song", 15, "Sig Oar", "Somebody", 2, id("artist", 9)),
		row("artist", 13, "Oar", "", 20), row("song", 16, "Signal", "Oar", 2, id("artist", 13)),
		row("artist", 14, "Plover", "", 3), row("song", 17, "Sand", "Plover", 1, id("artist", 14)), row("artist", 15, "Clover", "", 9), row("song", 18, "Field", "Clover", 12, id("artist", 15)),
		row("song", 19, "Flover", "Somebody", 1, id("artist", 9)),
		row("song", 20, "Broken", "Chest", 2, id("artist", 16)), row("artist", 16, "Chest", "", 2), row("song", 21, "Broken Chest", "Somebody", 1, id("artist", 9)),
		row("song", 22, "Broken Hearts", "Chest", 1, id("artist", 16)),
		row("artist", 17, "Heronn", "", 40), row("song", 23, "Overture", "Heronn", 1, id("artist", 17)), row("artist", 18, "Heron", "", 60), row("song", 24, "Reed", "Heron", 80, id("artist", 18)),
		row("artist", 7, "Gannet", "", 2), row("song", 10, "Nest", "Gannet", 2, id("artist", 7)), row("artist", 10, "Ganmet", "", 9), row("song", 11, "Egg", "Ganmet", 4, id("artist", 10)),
	})
	for _, tc := range []struct {
		kind, text, match string
		want              []string
	}{
		{"all", "bilie marlow", "strong", []string{id("song", 3), id("song", 4), id("artist", 1), id("song", 1), id("song", 2)}},
		{"song", "bilie marlow", "strong", []string{id("song", 3), id("song", 4), id("song", 1), id("song", 2)}},
		{"artist", "bilie marlow", "weak", []string{id("artist", 1)}}, // the first row here is a guess
		{"all", "bilie marlow kelp", "strong", []string{id("song", 4), id("song", 2)}},
		{"all", "hollis", "strong", []string{id("artist", 2), id("song", 5), id("album", 6), id("song", 6), id("artist", 3), id("song", 7)}},
		{"artist", "hollis", "strong", []string{id("artist", 2), id("artist", 3)}},
		{"all", "terns", "strong", []string{id("artist", 5), id("artist", 4), id("song", 8)}}, // known, so nothing to guess
		{"artist", "terns", "strong", []string{id("artist", 5), id("artist", 4)}},
		{"all", "sig oar", "strong", []string{id("artist", 12), id("song", 14), id("song", 15)}},    // a name, so not a title by Oar
		{"all", "plover", "strong", []string{id("artist", 14), id("song", 17)}},                     // somebody is called that, and Clover isn't famous
		{"all", "flover", "strong", []string{id("song", 19), id("artist", 15), id("song", 18)}},     // nobody is called that
		{"all", "broken chest", "strong", []string{id("song", 20), id("song", 21), id("song", 22)}}, // ranks as usual, but not ahead of the whole title
		{"all", "heronn", "strong", []string{id("artist", 17), id("song", 23)}},                     // credited often, if not for songs
		{"artist", "heronn", "strong", []string{id("artist", 17)}},
		{"all", "gannet", "strong", []string{id("artist", 7), id("song", 10)}}, // hardly better known
	} {
		if got, match := first(t, idx, tc.kind, tc.text); match != tc.match || !slices.Equal(got, tc.want) {
			t.Errorf("%s %q: %s %v; want %s %v", tc.kind, tc.text, match, got, tc.match, tc.want)
		}
	}
}

// One artist's work is found by the credited ID, whatever the name says.
func TestMusicByArtist(t *testing.T) {
	_, idx := snapshot(t, musicRows())
	lanterns := id("artist", 1)
	for _, tc := range []struct {
		kind, artist, text string
		want               []string
	}{
		{"song", lanterns, "", []string{id("song", 1), id("song", 2), id("song", 4)}},
		{"album", lanterns, "", []string{id("album", 1)}},
		{"song", id("artist", 2), "", []string{id("song", 3)}},
		{"song", lanterns, "low", []string{id("song", 1)}},
		{"song", lanterns, "lantern ro", []string{id("song", 4)}},
		{"song", lanterns, "lanterns", nil}, // a credit is not a title
		{"song", id("artist", 6), "", nil},
	} {
		found, err := idx.Music(t.Context(), catalog.Search{Kind: tc.kind, ArtistMBID: tc.artist, Text: tc.text, Limit: 20})
		var got []string
		for _, r := range found.Results {
			got = append(got, r.MBID)
		}
		if err != nil || !slices.Equal(got, tc.want) || found.HasMore || (found.Match == "none") != (len(tc.want) == 0) {
			t.Errorf("%s by %s %q: %v %s, %v; want %v", tc.kind, tc.artist[:1], tc.text, got, found.Match, err, tc.want)
		}
	}
}

// A page is a cut from one list, so any page size walks the same rows once.
func TestMusicPagesNeverRepeatOrReorder(t *testing.T) {
	artist := id("artist", 1)
	data := []catalog.Record{row("artist", 1, "Echo", "", 20)}
	for i := range 400 {
		kind := []string{"song", "album", "song"}[i%3]
		// Equal weights and repeated names leave the order to the tie-breaks.
		data = append(data, row(kind, i+10, []string{"Echo", "Echo Park", "Other"}[i%3], "Echo", i%4, artist))
	}
	_, idx := snapshot(t, data)
	for _, s := range []catalog.Search{{Text: "echo"}, {Text: "echo", Kind: "song"}, {Text: "ech"}, {Kind: "song", ArtistMBID: artist}, {Kind: "song", ArtistMBID: artist, Text: "echo"}} {
		var whole []string
		for _, size := range []int{50, 7} {
			var got []string
			for s.Offset, s.Limit = 0, size; ; s.Offset += size {
				found, err := idx.Music(t.Context(), s)
				if err != nil {
					t.Fatal(err)
				}
				for _, r := range found.Results {
					got = append(got, r.Kind+r.MBID)
				}
				if !found.HasMore {
					break
				}
			}
			unique := slices.Clone(got)
			slices.Sort(unique)
			if len(slices.Compact(unique)) != len(got) || len(got) < 60 {
				t.Fatalf("%+v: %d rows, repeats among them", s, len(got))
			}
			if size == 50 {
				whole = got
			} else if n := min(len(whole), len(got)); !slices.Equal(whole[:n], got[:n]) {
				t.Fatalf("%+v: page size changed the order", s)
			}
		}
	}
}

func TestMusicListsAnArtistInOrder(t *testing.T) {
	artist := id("artist", 1)
	song := func(n int, title, date string, weight int) catalog.Record {
		r := row("song", n, title, "Echo", weight, artist)
		r.ReleaseDate = date
		return r
	}
	// Listed as they should appear, built in the opposite order.
	want := []catalog.Record{
		song(1, "Wide", "1999", 9), song(2, "New", "2026-08-10", 2), song(3, "Same month", "2026-08", 2),
		song(4, "A", "2020-01-01", 2), song(5, "B", "2020-01-01", 2), song(6, "B", "2020-01-01", 2), song(7, "Undated", "", 2), song(8, "Rare", "2026-12-01", 1),
	}
	data := slices.Clone(want)
	slices.Reverse(data)
	_, idx := snapshot(t, data)
	page, err := idx.Music(t.Context(), catalog.Search{Kind: "song", ArtistMBID: artist, Limit: 20})
	if err != nil || len(page.Results) != len(want) {
		t.Fatalf("%+v, %v", page, err)
	}
	for i, e := range page.Results {
		if e.MBID != want[i].MBID {
			t.Errorf("row %d is %q; want %q", i, e.Title, want[i].Title)
		}
		// The reference finds the same song again without a search.
		if r, err := idx.SourceRecord(t.Context(), e.Kind, e.MBID, e.IndexRef); err != nil || r.Title != e.Title {
			t.Errorf("unusable reference %q: %v", e.IndexRef, err)
		}
	}
}
