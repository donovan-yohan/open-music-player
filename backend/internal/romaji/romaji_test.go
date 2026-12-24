package romaji

import "testing"

func TestLoosenTreatsSpellingsAlike(t *testing.T) {
	for _, same := range [][]string{
		{"shinzou", "shinzo", "sinzou", "sinzoo"},
		{"wosasageyo", "osasageyo"},
		{"tsuki", "tuki"},
		{"fuyu", "huyu"},
		{"jikan", "zikan"},
		{"jyoshi", "joshi", "zyosi"},
		{"matcha", "maccha", "mattya"},
		{"shimbun", "shinbun", "sinbun"},
		{"toukyou", "tokyo", "tookyoo"},
		{"ohno", "ono", "oono"},
		{"sensei", "sensee"},
		{"onna", "onnna"},
		{"vaiorin", "baiorin"},
	} {
		for _, spelling := range same[1:] {
			if Loosen(spelling) != Loosen(same[0]) {
				t.Errorf("Loosen(%q) = %q, Loosen(%q) = %q; want the same key",
					spelling, Loosen(spelling), same[0], Loosen(same[0]))
			}
		}
	}
	for _, different := range [][2]string{{"kite", "kitte"}, {"haru", "waru"}, {"kaki", "kagi"}} {
		if Loosen(different[0]) == Loosen(different[1]) {
			t.Errorf("%q and %q must stay different", different[0], different[1])
		}
	}
}

func TestFromKana(t *testing.T) {
	for in, typed := range map[string]string{
		"ヨルシカ":       "yorushika",
		"あいみょん":      "aimyon",
		"うっせぇわ":      "usseewa",
		"チャットモンチー":   "chattomonchii",
		"フォーエバー":     "fooebaa",
		"ジェラシー":      "jerashii",
		"パーティー":      "paatii",
		"ヴァイオリン":     "vaiorin",
		"ウィスキー":      "wisukii",
		"まっちゃ":       "matcha",
		"こんにちは":      "konnichiha",
		"きゃりーぱみゅぱみゅ": "kyarii pamyu pamyu",
	} {
		want := ""
		for _, r := range typed {
			if r != ' ' {
				want += string(r)
			}
		}
		if got := Loosen(FromKana(in)); got != Loosen(want) {
			t.Errorf("%s = %q, want %q", in, got, Loosen(want))
		}
	}
}

func TestQuery(t *testing.T) {
	for in, want := range map[string]string{
		"yoru ni kakeru":            "'yorunikakeru':* | ('yoru.' & 'nikakeru':*) | ('yoruni':* & 'kakeru':*)",
		"Kaze":                      "'kaze.'",
		"matsubara miki":            "'matubaramiki':* | ('matubara':* & 'miki.')",
		"one":                       "'one.'",
		"to me":                     "",
		"so you":                    "",
		"me":                        "",
		"夜に駆ける":                     "",
		"beyoncé 夜":                 "",
		"!!!":                       "",
		"':* | 'x'":                 "",
		"a b c d e f g h i j k l m": "",
	} {
		if got := Query(in, ""); got != want {
			t.Errorf("Query(%q) = %q, want %q", in, got, want)
		}
	}
	if got, want := Query("miki matsubara", "B"), "'mikimatubara':*B | ('miki.':B & 'matubara':*B)"; got != want {
		t.Errorf("artist query = %q, want %q", got, want)
	}
}
