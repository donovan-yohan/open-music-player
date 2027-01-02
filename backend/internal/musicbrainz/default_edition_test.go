package musicbrainz

import (
	"slices"
	"testing"
)

func TestDefaultEdition(t *testing.T) {
	edition := func(id, status, date, country string, formats ...string) DiscoverEdition {
		return DiscoverEdition{ReleaseMBID: id, Status: status, Date: date, Country: country, Formats: formats, DiscCount: 1}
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
