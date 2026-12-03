package lyrics

import (
	"slices"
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

func TestTTMLTimingModeNamespaces(t *testing.T) {
	const internal = `http://music.apple.com/lyric-ttml-internal`
	const extensions = `http://itunes.apple.com/lyric-ttml-extensions`
	for _, tc := range []struct {
		name, namespace, modes string
		words                  int
		wantErr                error
	}{
		{"internal-line", internal, ` itunes:timing="Line"`, 0, nil},
		{"internal-word", internal, ` itunes:timing="Word"`, 3, nil},
		{"internal-absent", internal, ``, 3, nil},
		{"internal-unsupported", internal, ` itunes:timing="Other"`, 0, errFormat},
		{"extensions-line", extensions, ` itunes:timing="Line"`, 0, nil},
		{"extensions-word", extensions, ` itunes:timing="Word"`, 3, nil},
		{"conflicting-modes", internal, ` itunes:timing="Line" xmlns:ext="` + extensions + `" ext:timing="Word"`, 0, errFormat},
	} {
		t.Run(tc.name, func(t *testing.T) {
			raw := strings.Replace(sampleTTML, extensions+`" itunes:timing="Word"`, tc.namespace+`"`+tc.modes, 1)
			lines, _, err := parseTTML(raw, 10000)
			if err != tc.wantErr || (err == nil && (len(lines) != 1 || len(lines[0].Words) != tc.words)) || (err != nil && lines != nil) {
				t.Fatalf("lines = %#v, error = %v; want %d words, error = %v", lines, err, tc.words, tc.wantErr)
			}
		})
	}
}

func TestTTMLMissingWordTimingStillKeepsLine(t *testing.T) {
	raw := strings.Replace(sampleTTML, `<span begin="1.3s" dur=".7s">影</span>`, `<span>影</span>`, 1)
	lines, _, err := parseTTML(raw, 10000)
	if err != nil || len(lines) != 1 || lines[0].Text != "月影 &星" || lines[0].Words != nil {
		t.Fatalf("expected complete line without word timing, got %#v, error = %v", lines, err)
	}
}

func TestTTMLZeroDurationSeparatorRetainsTextAndTiming(t *testing.T) {
	for name, separator := range map[string]string{
		"previous-end":     `<span begin="2s" end="2s"> </span>`,
		"zero-placeholder": `<span begin="00:00.000" end="00:00.000"> </span>`,
		"zero-duration":    `<span begin="2s" dur="0s"> </span>`,
	} {
		t.Run(name, func(t *testing.T) {
			raw := strings.Replace(sampleTTML, ` <span begin="2s"`, separator+`<span begin="2s"`, 1)
			lines, dur, err := parseTTML(raw, 10000)
			if err != nil || len(lines) != 1 || dur != 10000 {
				t.Fatalf("lines = %#v; dur = %d; error = %v", lines, dur, err)
			}
			line := lines[0]
			want := []Word{{StartMS: 1000, EndMS: 1300, Text: "月"}, {StartMS: 1300, EndMS: 2000, Text: "影 "}, {StartMS: 2000, EndMS: 3000, Text: "&星"}}
			if line.StartMS != 1000 || line.EndMS != 3000 || line.Text != "月影 &星" || !slices.Equal(line.Words, want) {
				t.Fatalf("unexpected line/spans: %#v", line)
			}
		})
	}
}

func TestTTMLStillRejectsInvalidTimedSpans(t *testing.T) {
	for name, span := range map[string]string{
		"zero-length-text":              `<span begin="2s" end="2s">word</span>`,
		"zero-length-text-in-line-mode": `<span begin="2s" end="2s">word</span>`,
		"out-of-cue-text":               `<span begin="0s" end="0.5s">word</span>`,
		"nonzero-before-cue":            `<span begin="0.5s" end="0.5s"> </span>`,
		"past-cue":                      `<span begin="4s" end="4s"> </span>`,
		"reversed":                      `<span begin="2s" end="1.9s"> </span>`,
		"malformed-end":                 `<span begin="0s" end="bogus"> </span>`,
		"missing-end":                   `<span begin="0s"> </span>`,
		"inconsistent-duration":         `<span begin="2s" end="2s" dur="1s"> </span>`,
		"positive-length-blank":         `<span begin="1.3s" end="2s"> </span>`,
		"zero-length-empty":             `<span begin="2s" end="2s"></span>`,
	} {
		t.Run(name, func(t *testing.T) {
			raw := strings.Replace(sampleTTML, ` <span begin="2s"`, span+`<span begin="2s"`, 1)
			if name == "zero-length-text-in-line-mode" {
				raw = strings.Replace(raw, `itunes:timing="Word"`, `itunes:timing="Line"`, 1)
			}
			if lines, _, err := parseTTML(raw, 10000); err != errFormat || lines != nil {
				t.Fatalf("invalid span returned lines = %#v, error = %v", lines, err)
			}
		})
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
