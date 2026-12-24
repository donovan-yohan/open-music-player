package textfold

import "testing"

func TestFold(t *testing.T) {
	for in, want := range map[string]string{
		"Beyoncé":           "beyonce",
		"ROSALÍA":           "rosalia",
		"Tití Me Preguntó":  "titi me pregunto",
		"Ça plane pour moi": "ca plane pour moi",
		"Beyonce\u0301":     "beyonce",
		"Mañana":            "manana",
		"Sigur Rós":         "sigur ros",
		"MØ":                "mo",
		"Cœur de pirate":    "coeur de pirate",
		"ＴＡＮＵＫＩ":            "tanuki",
		"𝙏𝘼𝙉𝙐𝙆𝙄":             "tanuki",
		"ガラス":               "ガラス",
		"ｶﾞﾗｽ":              "ガラス",
		"뉴진스":               "뉴진스",
	} {
		if got := Fold(in); got != want {
			t.Errorf("Fold(%q) = %q, want %q", in, got, want)
		}
	}
	if Fold("が") == Fold("か") {
		t.Error("kana voicing marks must survive")
	}
}

func TestWords(t *testing.T) {
	for in, want := range map[string]string{
		"Jay-Z - Don’t Stop!": "jay z dont stop",
		"夜に駆ける (Racing)":      "夜に駆ける racing",
		" ~ ":                 "",
	} {
		if got := Words(in); got != want {
			t.Errorf("Words(%q) = %q, want %q", in, got, want)
		}
	}
}
