package mbexport

import (
	"fmt"
	"slices"
	"strings"
	"testing"
	"unicode/utf8"
)

const artistID = "10000000-0000-4000-8000-000000000001"
const groupID = "20000000-0000-4000-8000-000000000001"
const songID = "30000000-0000-4000-8000-000000000001"

func TestWireLimits(t *testing.T) {
	s := source{row: row{Kind: "song", MBID: songID, Title: "\t A\n B\x19C ", Artist: "Artist", Version: strings.Repeat("歌", 700),
		Aliases: []string{" A B C", "Other\tname", "Other name", ""}},
		Members: []credit{{artistID, "Alias", "Artist"}, {artistID, "Artist", "Artist"}},
		Groups:  []placement{{groupID, "Record", date{2020, 2, 29}, 1}}}
	r, limited, err := s.project()
	if err != nil || !limited || r.Title != "A B C" || !slices.Equal(r.Aliases, []string{"Other name"}) || len(r.Version) != 2046 || !utf8.ValidString(r.Version) ||
		!slices.Equal(r.ArtistMBIDs, []string{artistID}) || !slices.Equal(r.Credits, []string{"Alias", "Artist"}) || r.ReleaseDate != "2020-02-29" || r.AlbumMBID != groupID {
		t.Fatalf("projected fields %q %v %v %v %s %s limited=%t bytes=%d err=%v", r.Title, r.Aliases, r.ArtistMBIDs, r.Credits, r.ReleaseDate, r.AlbumMBID, limited, len(r.Version), err)
	}
}

func TestPrecisionAndDirectLinks(t *testing.T) {
	for d, want := range map[date]string{
		{2024, 0, 0}: "2024", {2024, 2, 0}: "2024-02", {2024, 2, 29}: "2024-02-29",
		{2023, 2, 29}: "", {0, 1, 1}: "", {2022, 0, 30}: "", {2020, 13, 1}: "", {2023, 1, 32}: "",
	} {
		if got := d.format(); got != want {
			t.Errorf("date %v = %q, want %q", d, got, want)
		}
	}
	for _, raw := range []string{
		"https://www.youtube.com/watch?v=abcDEF123_-", "https://music.youtube.com/watch?v=abcDEF123_-&list=other",
		"https://music.youtube.com/watch?v=abcDEF123_-&v=defABC123_-", "https://music.youtube.com/watch?v=short",
		"https://soundcloud.com/one/sets", "https://soundcloud.com/artist/track?secret_token=hidden",
		"https://soundcloud.com/artist/track/more", "https://soundcloud.com/artist", "https://soundcloud.com/artist/track#fragment",
	} {
		if directURL(raw) != "" {
			t.Errorf("accepted non-track or ambiguous URL %q", raw)
		}
	}
}

func TestHighFanout(t *testing.T) {
	s := source{row: row{Kind: "song", MBID: songID, Title: "Collaboration", Artist: "Collective"}}
	for i := 1; i <= 513; i++ {
		s.Groups = append(s.Groups, placement{fmt.Sprintf("20000000-0000-4000-8000-%012d", i), "Collection", date{2020}, 1})
		if i <= 129 {
			name := fmt.Sprintf("Contributor %d", i)
			s.Members = append(s.Members, credit{fmt.Sprintf("10000000-0000-4000-8000-%012d", i), name, name})
			s.Aliases = append(s.Aliases, fmt.Sprintf("Version %d", i))
		}
		if i <= 33 {
			s.SourceURLs = append(s.SourceURLs, fmt.Sprintf("https://soundcloud.com/example/bloom-%d", i))
		}
	}
	r, limited, err := s.project()
	if err != nil || !limited || len(r.ArtistMBIDs) != 128 || len(r.Credits) != 128 || len(r.Aliases) != 128 || len(r.AlbumMBIDs) != 512 || len(r.SourceURLs) != 32 || r.AlbumMBID != groupID {
		t.Fatalf("artist IDs=%d credits=%d aliases=%d groups=%d links=%d limited=%t err=%v", len(r.ArtistMBIDs), len(r.Credits), len(r.Aliases), len(r.AlbumMBIDs), len(r.SourceURLs), limited, err)
	}
}
