package catalog

import "testing"

func TestRecommendationNeverNamesAnUnsharedEdition(t *testing.T) {
	seed := Seed{Record: Record{Identity: Identity{AlbumMBID: "single", Album: "Original single"}, AlbumMBIDs: []string{"anthology"}}}
	rec := Record{Identity: Identity{MBID: "other", AlbumMBID: "album", Album: "Different album"}, AlbumMBIDs: []string{"anthology"}}
	picks := func() []Entry {
		return Suggestions([]Seed{seed}, []Suggestion{{Hit: Hit{Record: rec, Entry: Entry{Identity: rec.Identity}}}})
	}
	if got := picks(); len(got) != 1 || got[0].Reason != "From the same album" {
		t.Fatalf("shared placement is not the seed single: %+v", got)
	}
	rec.AlbumMBIDs = []string{"single"}
	if got := picks(); len(got) != 1 || got[0].Reason != "Also on Original single" {
		t.Fatal(got)
	}
	rec.AlbumMBIDs = nil
	if got := picks(); len(got) != 0 {
		t.Fatal(got)
	}
}
