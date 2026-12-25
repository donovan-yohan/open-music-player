package matcher

import (
	"strings"
	"testing"
)

func TestParseTitleArtistOrder(t *testing.T) {
	for _, tc := range []struct {
		title, known, artist, track string
	}{
		{"Jay-Z - Dead Presidents II", "", "Jay-Z", "Dead Presidents II"},
		{"マクロスMACROSS 82-99 - Fun Tonight", "", "マクロスMACROSS 82-99", "Fun Tonight"},
		{"Fred again..- Delilah", "", "Fred again..", "Delilah"},
		{"T-Pain Buy U A Drank", "", "", "T-Pain Buy U A Drank"},
		{"pyxis, Sweetpea, Genesis Elijah & Kathryn Brenna - Fools", "", "pyxis, Sweetpea, Genesis Elijah & Kathryn Brenna", "Fools"},
		{"Radiant Memories - TANUKI", "", "Radiant Memories", "TANUKI"},
		{"Radiant Memories - TANUKI", "TANUKI", "TANUKI", "Radiant Memories"},
		{"Radiant Memories - TANUKI", "TANUKI - Topic", "TANUKI", "Radiant Memories"},
		{"Radiant Memories - TANUKI (Slowed + Reverb)", "Tanuki", "TANUKI", "Radiant Memories (Slowed + Reverb)"},
		{"Plastic Love - Mariya Takeuchi (竹内 まりや)", "Mariya Takeuchi", "Mariya Takeuchi (竹内 まりや)", "Plastic Love"},
		{"Malamente - ROSALIA", "ROSALÍA", "ROSALIA", "Malamente"},
		{"米津玄師 Kenshi Yonezu - Lemon", "Kenshi Yonezu 米津玄師", "米津玄師 Kenshi Yonezu", "Lemon"},
		{"\"Idol\" - YOASOBI", "YOASOBI", "YOASOBI", "Idol"},
		{"Radiant Memories - TANUKI (𝙨𝙡𝙤𝙬𝙚𝙙) | Extended", "TANUKI", "TANUKI", "Radiant Memories (𝙨𝙡𝙤𝙬𝙚𝙙) | Extended"},
		{"Artist 'Song -stay with me' - Live", "", "Artist 'Song -stay with me'", "Live"},
		{"ROSALÍA (Cap.1 - Augurio) - Malamente", "", "ROSALÍA (Cap.1 - Augurio)", "Malamente"},
		{"Lemon/ Kenshi Yonezu - lyrics [Kanji, Romaji, ENG]", "", "", "Lemon/ Kenshi Yonezu - lyrics [Kanji, Romaji, ENG]"},
		{"Oasis | Wonderwall - Live at Wembley", "Oasis", "Oasis", "Wonderwall - Live at Wembley"},
		{"廻廻奇譚 - Eve MV", "Eve", "Eve", "廻廻奇譚"},
		{"廻廻奇譚 - Eve MV(Live Film ver)", "Eve", "Eve", "廻廻奇譚 (Live Film ver)"},
		{"涙そうそう - 夏川りみ（フル）", "夏川りみ", "夏川りみ", "涙そうそう （フル）"},
		{"Canción del mariachi- Antonio Banderas (letra)", "Antonio Banderas", "Antonio Banderas", "Canción del mariachi (letra)"},
		{"Song - Miki Furukawa (フルカワミキ)", "Miki Furukawa", "Miki Furukawa (フルカワミキ)", "Song"},
		{"Song - Eve (フルバージョン)", "Eve", "Eve", "Song (フルバージョン)"},
		{"Song - Official Music Video", "", "", "Song - Official Music Video"},
		{"Song - Full Music Video", "", "", "Song - Full Music Video"},
		{"Song - Official MV", "", "", "Song - Official MV"},
		{"Eve - 廻廻奇譚 MV", "Eve", "Eve", "廻廻奇譚 MV"},
		{"TANUKI - 腕の中でDancin'", "Artzie Music", "TANUKI", "腕の中でDancin'"},
	} {
		got := ParseTitle(tc.title, tc.known)
		if got.Artist != tc.artist || got.Track != tc.track {
			t.Errorf("ParseTitle(%q, %q) = %q / %q, want %q / %q", tc.title, tc.known, got.Artist, got.Track, tc.artist, tc.track)
		}
	}
}

func TestSplitTitleRefusesOversizedInput(t *testing.T) {
	if _, ok := SplitTitle("[" + strings.Repeat("x - ", 100_000)); ok {
		t.Fatal("an oversized title was split")
	}
}
