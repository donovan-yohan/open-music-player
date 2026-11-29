package lyrics

import (
	"strings"
	"testing"
)

const sampleTTML = `<tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata" xmlns:itunes="http://itunes.apple.com/lyric-ttml-extensions" itunes:timing="Word"><head><metadata><ttm:title>Reference only</ttm:title></metadata></head><body dur="00:10.000"><div begin="1s" end="4s"><p begin="00:01.000" end="3s"><span begin="1s" end="1.3s">月</span><span begin="1.3s" dur=".7s">影</span> <span begin="2s" end="3s">&amp;星</span><span ttm:role="x-translation">Do not include</span><span ttm:role="x-bg"><span>別</span></span></p></div></body></tt>`

func TestTTMLUsesSourceRelativeSpansAndRetainsInterSpanSpace(t *testing.T) {
	lines, dur, err := parseTTML(sampleTTML, 10000)
	if err != nil || len(lines) != 1 || dur != 10000 {
		t.Fatalf("lines = %#v; dur = %d; error = %v", lines, dur, err)
	}
	line := lines[0]
	if line.StartMS != 1000 || line.EndMS != 3000 || line.Text != "月影 &星" || len(line.Words) != 3 || line.Words[1] != (Word{StartMS: 1300, EndMS: 2000, Text: "影 "}) {
		t.Fatalf("unexpected line/spans: %#v", line)
	}
}

func TestTTMLRejectsUnsafeOrUnsupportedMarkup(t *testing.T) {
	for _, raw := range []string{
		`<!DOCTYPE tt [<!ENTITY e SYSTEM "file:///private">]>` + sampleTTML,
		strings.Replace(sampleTTML, "<body", "<?other staging?><body", 1),
		strings.Replace(sampleTTML, "<body", "<body timeContainer=\"seq\"", 1),
		strings.Replace(sampleTTML, "<div begin=", `<div><script src="https://example.com">text</script></div><div begin=`, 1),
		strings.Replace(sampleTTML, "begin=\"1s\"", "begin=\"1f\"", 1),
		strings.Replace(sampleTTML, "body dur=\"00:10.000\"", "body dur=\"2s\"", 1),
		strings.Replace(sampleTTML, "<metadata>", "<metadata>"+strings.Repeat("<a>", 40)+strings.Repeat("</a>", 40), 1),
		sampleTTML + `<tt xmlns="http://www.w3.org/ns/ttml"/>`,
	} {
		if lines, _, err := parseTTML(raw, 10000); err == nil || lines != nil {
			t.Fatalf("unsafe or unsupported TTML returned lines = %#v, error = %v", lines, err)
		}
	}
}
