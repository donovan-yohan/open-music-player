package indexer

import (
	"strings"

	"github.com/openmusicplayer/backend/internal/textfold"
)

// knownArtists corrects well-known artists whose names the dictionary misreads.
// Nothing in the database holds MusicBrainz sort names or aliases to use instead.
var knownArtists = artistReadings(
	"山下 達郎", "yamashita tatsuro",
	"米津 玄師", "yonezu kenshi",
	"藤井 風", "fujii kaze",
	"星野 源", "hoshino gen",
	"菅田 将暉", "suda masaki",
	"秦 基博", "hata motohiro",
	"久石 譲", "hisaishi joe",
	"坂本 真綾", "sakamoto maaya",
	"鏡音 リン", "kagamine rin",
	"中島 美嘉", "nakashima mika",
	"家入 レオ", "ieiri leo",
	"幾田 りら", "ikuta lilas",
	"崎山 蒼志", "sakiyama soushi",
	"近藤 浩治", "kondo koji",
	"光田 康典", "mitsuda yasunori",
	"森高 千里", "moritaka chisato",
	"一青 窈", "hitoto yo",
	"元 ちとせ", "hajime chitose",
	"手嶌 葵", "teshima aoi",
	"森山 直太朗", "moriyama naotaro",
	"川谷 絵音", "kawatani enon",
	"大黒 摩季", "ooguro maki",
	"星街 すいせい", "hoshimachi suisei",
	"宝鐘 マリン", "houshou marine",
	"聖飢魔 II", "seikima ii",
)

// artistReadings takes each name with its parts spaced, and matches it both ways.
func artistReadings(pairs ...string) *strings.Replacer {
	var replacements []string
	for i := 0; i < len(pairs); i += 2 {
		name, reading := textfold.Words(pairs[i]), " "+pairs[i+1]+" "
		replacements = append(replacements, name, reading, strings.ReplaceAll(name, " ", ""), reading)
	}
	return strings.NewReplacer(replacements...)
}
