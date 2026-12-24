package romaji

import (
	"strings"
	"unicode/utf8"
)

var kana = map[rune]string{
	'ア': "a", 'イ': "i", 'ウ': "u", 'エ': "e", 'オ': "o", 'カ': "ka", 'キ': "ki", 'ク': "ku", 'ケ': "ke", 'コ': "ko",
	'ガ': "ga", 'ギ': "gi", 'グ': "gu", 'ゲ': "ge", 'ゴ': "go", 'サ': "sa", 'シ': "si", 'ス': "su", 'セ': "se", 'ソ': "so",
	'ザ': "za", 'ジ': "zi", 'ズ': "zu", 'ゼ': "ze", 'ゾ': "zo", 'タ': "ta", 'チ': "ti", 'ツ': "tu", 'テ': "te", 'ト': "to",
	'ダ': "da", 'ヂ': "zi", 'ヅ': "zu", 'デ': "de", 'ド': "do", 'ナ': "na", 'ニ': "ni", 'ヌ': "nu", 'ネ': "ne", 'ノ': "no",
	'ハ': "ha", 'ヒ': "hi", 'フ': "hu", 'ヘ': "he", 'ホ': "ho", 'バ': "ba", 'ビ': "bi", 'ブ': "bu", 'ベ': "be", 'ボ': "bo",
	'パ': "pa", 'ピ': "pi", 'プ': "pu", 'ペ': "pe", 'ポ': "po", 'マ': "ma", 'ミ': "mi", 'ム': "mu", 'メ': "me", 'モ': "mo",
	'ヤ': "ya", 'ユ': "yu", 'ヨ': "yo", 'ラ': "ra", 'リ': "ri", 'ル': "ru", 'レ': "re", 'ロ': "ro", 'ワ': "wa", 'ヰ': "i",
	'ヱ': "e", 'ヲ': "o", 'ン': "n", 'ヴ': "bu", 'ヵ': "ka", 'ヶ': "ke",
}

var smallKana = map[rune]string{
	'ァ': "a", 'ィ': "i", 'ゥ': "u", 'ェ': "e", 'ォ': "o", 'ャ': "ya", 'ュ': "yu", 'ョ': "yo", 'ヮ': "wa",
}

// beforeSmallVowel holds the consonant a kana keeps when a small vowel follows,
// as in フォ (fo) or ティ (ti). Other pairs, as in ねぇ, only lengthen the vowel.
var beforeSmallVowel = map[rune]string{
	'フ': "f", 'ヴ': "b", 'ウ': "w", 'ツ': "ts", 'ク': "kw", 'グ': "gw",
	'シ': "sy", 'チ': "ty", 'ジ': "zy", 'イ': "y",
	'テ': "t", 'ト': "t", 'デ': "d", 'ド': "d",
}

// FromKana spells kana in romaji for Loosen. Anything else is copied unchanged.
func FromKana(value string) string {
	var out strings.Builder
	var prev rune
	double := false
	for _, r := range value {
		if r >= 'ぁ' && r <= 'ゖ' {
			r += 'ァ' - 'ぁ'
		}
		if r == 'ー' {
			continue
		}
		if r == 'ッ' {
			double = true
			continue
		}
		if small, ok := smallKana[r]; ok {
			written, base := out.String(), kana[prev]
			vowel := strings.HasSuffix(base, small)
			switch {
			case len(small) == 2 && len(base) == 2 && base[1] == 'i':
				out.Reset()
				out.WriteString(written[:len(written)-1] + small)
			case len(small) == 1 && !vowel && beforeSmallVowel[prev] != "":
				out.Reset()
				out.WriteString(written[:len(written)-len(base)] + beforeSmallVowel[prev] + small)
			default:
				out.WriteString(small)
			}
			prev = 0
			continue
		}
		mora, ok := kana[r]
		if !ok {
			mora = string(r)
		}
		if double && ok && strings.IndexByte("aeioun", mora[0]) < 0 {
			out.WriteByte(mora[0])
		}
		double = false
		out.WriteString(mora)
		prev = r
	}
	return out.String()
}

// IsKana reports whether value is written only in kana.
func IsKana(value string) bool {
	return value != "" && !strings.ContainsFunc(value, func(r rune) bool {
		return !(r >= 'ぁ' && r <= 'ゖ' || r >= 'ァ' && r <= 'ヺ' || r == 'ー')
	})
}

// StartsMidSound reports whether value begins with a kana that only modifies the
// one before it.
func StartsMidSound(value string) bool {
	r, _ := utf8.DecodeRuneInString(value)
	if r >= 'ぁ' && r <= 'ゖ' {
		r += 'ァ' - 'ぁ'
	}
	_, small := smallKana[r]
	return small || r == 'ー'
}
