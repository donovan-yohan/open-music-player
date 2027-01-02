package musicbrainz

import (
	"slices"
	"testing"
)

func TestDefaultEdition(t *testing.T) {
	edition := func(id, status, date, country string, formats ...string) DiscoverEdition {
		return DiscoverEdition{ReleaseMBID: id, Status: status, Date: date, Country: country, Formats: formats, DiscCount: 1}
	}
	songs := func(e DiscoverEdition, n int, note string) DiscoverEdition {
		e.ListedTracks, e.Disambiguation = &n, note
		return e
	}
	empty := edition("empty", "Official", "2020-01-01", "XW", "Digital Media")
	empty.DiscCount = 0
	for _, tt := range []struct {
		name     string
		editions []DiscoverEdition
		want     string
	}{
		{"earliest official full date", []DiscoverEdition{
			edition("later", "Official", "2026-09-22", "KR", "CD"),
			edition("bootleg", "Bootleg", "2026-08-01", "XW", "Digital Media"),
			edition("original", "Official", "2026-08-10", "KR", "CD"),
			edition("vague", "Official", "2026", "XW", "Digital Media"),
		}, "original"},
		{"digital, then worldwide, then ID on one day", []DiscoverEdition{
			edition("a-cd", "Official", "2026-08-10", "XW", "CD"),
			edition("b-korea", "Official", "2026-08-10", "KR", "Digital Media"),
			edition("d-world", "Official", "2026-08-10", "XW", "Digital Media"),
			edition("c-world", "Official", "2026-08-10", "XW", "Digital Media"),
		}, "c-world"},
		{"earliest dated without an official one", []DiscoverEdition{
			edition("undated", "Official", "", "XW", "Digital Media"),
			edition("newer", "Promotion", "2001-02", "US", "CD"),
			edition("older", "", "1999", "GB", "12\" Vinyl"),
		}, "older"},
		{"the album before a box with the original's date", []DiscoverEdition{
			songs(edition("box", "Official", "1969-09-26", "XW", "Digital Media"), 40, "super deluxe"),
			songs(edition("original", "Official", "1969-09-26", "GB", "12\" Vinyl"), 17, ""),
			songs(edition("reissue", "Official", "1987-10-19", "JP", "CD"), 17, ""),
		}, "original"},
		{"an original known only by its year", []DiscoverEdition{
			songs(edition("box", "Official", "1969-09-26", "XW", "Digital Media"), 40, ""),
			songs(edition("original", "Official", "1969", "GB", "12\" Vinyl"), 17, ""),
		}, "original"},
		{"not the version that lost two songs abroad", []DiscoverEdition{
			songs(edition("original", "Official", "1965-12-03", "GB", "12\" Vinyl"), 14, ""),
			songs(edition("abroad", "Official", "1965-12-06", "US", "12\" Vinyl"), 12, ""),
			songs(edition("abroad too", "Official", "1965-12-06", "CA", "12\" Vinyl"), 12, ""),
		}, "original"},
		{"not a later cut-down issue", []DiscoverEdition{
			songs(edition("original", "Official", "2001-05-01", "GB", "CD"), 14, ""),
			songs(edition("budget", "Official", "2005-05-01", "GB", "CD"), 10, ""),
		}, "original"},
		{"not a single song issued a day later", []DiscoverEdition{
			songs(edition("original", "Official", "2026-08-10", "XW", "Digital Media"), 6, ""),
			songs(edition("excerpt", "Official", "2026-08-11", "XW", "Digital Media"), 1, ""),
		}, "original"},
		{"uncensored", []DiscoverEdition{
			songs(edition("a-clean", "Official", "2016-04-23", "XW", "Digital Media"), 12, "clean"),
			songs(edition("explicit", "Official", "2016-04-23", "US", "Digital Media"), 12, "explicit"),
		}, "explicit"},
		{"uncensored though it came a day later", []DiscoverEdition{
			songs(edition("clean", "Official", "2024-06-20", "XW", "Digital Media"), 13, "clean"),
			songs(edition("explicit", "Official", "2024-06-21", "XW", "Digital Media"), 13, ""),
		}, "explicit"},
		{"songs before videos", []DiscoverEdition{
			songs(edition("a-films", "Official", "2020-12-11", "XW", "Digital Media"), 15, "visual album"),
			songs(edition("songs", "Official", "2020-12-11", "XW", "Digital Media"), 15, "explicit"),
		}, "songs"},
		{"a longer edition before a concert film", []DiscoverEdition{
			songs(edition("film", "Official", "2011-11-20", "US", "DVD-Video"), 16, ""),
			songs(edition("film again", "Official", "2012-11-20", "US", "Blu-ray"), 16, ""),
			songs(edition("songs", "Official", "2011-11-21", "US", "CD", "DVD-Video"), 36, ""),
		}, "songs"},
		{"the ordinary mix", []DiscoverEdition{
			songs(edition("a-atmos", "Official", "2024-05-17", "XW", "Digital Media"), 10, "explicit, Dolby Atmos mix"),
			songs(edition("b-360", "Official", "2024-05-17", "XW", "Digital Media"), 10, "360 Reality Audio mix"),
			songs(edition("stereo", "Official", "2024-05-18", "XW", "Digital Media"), 10, ""),
		}, "stereo"},
		{"an old stereo label is no other mix", []DiscoverEdition{
			songs(edition("original", "Official", "1968-04-03", "US", "12\" Vinyl"), 12, `"360 sound" stereo`),
			songs(edition("reissue", "Official", "1988-07-01", "US", "CD"), 12, ""),
		}, "original"},
		{"a video when that is all there is", []DiscoverEdition{
			songs(edition("film", "Official", "2011-11-21", "US", "DVD-Video"), 20, ""),
			songs(edition("bootleg", "Bootleg", "2011-01-01", "US", "CD"), 20, ""),
		}, "film"},
		{"an edition with nothing on it comes last", []DiscoverEdition{
			songs(edition("blank", "Official", "2022-02-25", "XW", "Digital Media"), 0, ""),
			songs(edition("real", "Official", "2022-03", "US", "CD"), 11, ""),
		}, "real"},
		{"no media is not an edition to open", []DiscoverEdition{empty, edition("real", "Official", "2021-01-01", "US", "CD")}, "real"},
	} {
		t.Run(tt.name, func(t *testing.T) {
			for range 2 {
				got, ok := DefaultEdition(tt.editions)
				if !ok || got.ReleaseMBID != tt.want {
					t.Fatalf("got %q, %v; want %q", got.ReleaseMBID, ok, tt.want)
				}
				slices.Reverse(tt.editions)
			}
		})
	}
	first, ok := DefaultEdition([]DiscoverEdition{edition("first", "", "", ""), edition("second", "", "", "")})
	if !ok || first.ReleaseMBID != "first" {
		t.Fatalf("undated: got %q, %v", first.ReleaseMBID, ok)
	}
	if _, ok := DefaultEdition([]DiscoverEdition{empty}); ok {
		t.Fatal("an edition without media was chosen")
	}
}
