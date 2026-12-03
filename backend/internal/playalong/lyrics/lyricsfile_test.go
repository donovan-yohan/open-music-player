package lyrics

import (
	"strings"
	"testing"
)

const wordFile = `version: '1.0'
metadata:
  title: 月影
  artist: 原作者
  album: 月影
  duration_ms: 10000
lines:
  - text: '月影 です'
    start_ms: 1200
    end_ms: 3000
    words:
      - {text: '月', start_ms: 1200, end_ms: 1400}
      - {text: '影 ', start_ms: 1500, end_ms: 2300}
      - {text: 'です', start_ms: 2300, end_ms: 2900}
`

func TestLyricsfilePreservesJapaneseAndProviderEnds(t *testing.T) {
	doc, err := parseLyricsfile(wordFile, 10000)
	if err != nil {
		t.Fatal(err)
	}
	if fidelity(doc.Lines) != "word" || len(doc.Lines) != 1 || len(doc.Lines[0].Words) != 3 || doc.Lines[0].Text != "月影 です" || doc.Lines[0].Words[1] != (Word{StartMS: 1500, EndMS: 2300, Text: "影 "}) || doc.Lines[0].EndMS != 3000 {
		t.Fatalf("unexpected normalization: %#v", doc.Lines)
	}
}

func TestLyricsfileDoesNotGuessWords(t *testing.T) {
	for _, raw := range []string{
		strings.Replace(wordFile, ", end_ms: 1400", "", 1),
		wordFile + "  - {text: '次', start_ms: 3100}\n",
	} {
		doc, err := parseLyricsfile(raw, 10000)
		if err != nil || len(doc.Lines) == 0 || fidelity(doc.Lines) != "line" {
			t.Fatalf("expected line-only response, got %#v, %v", doc, err)
		}
		for _, line := range doc.Lines {
			if line.Words != nil {
				t.Fatalf("retained partial words: %#v", line)
			}
		}
	}
}

func TestLyricsfileZeroDurationWordRetainsLineTiming(t *testing.T) {
	raw := strings.Replace(wordFile, "end_ms: 2300}", "end_ms: 1500}", 1)
	doc, err := parseLyricsfile(raw, 10000)
	if err != nil || len(doc.Lines) != 1 {
		t.Fatalf("lines = %#v, error = %v", doc.Lines, err)
	}
	if line := doc.Lines[0]; line.StartMS != 1200 || line.EndMS != 3000 || line.Text != "月影 です" || line.Words != nil {
		t.Fatalf("expected complete line without word timing, got %#v", line)
	}
}

func TestLyricsfileRejectsInvalidWordIntervals(t *testing.T) {
	for name, segment := range map[string]string{
		"reversed":          "start_ms: 1500, end_ms: 1499",
		"zero-end-reversed": "start_ms: 1500, end_ms: 0",
		"before-line":       "start_ms: 1199, end_ms: 1199",
		"past-line":         "start_ms: 3001, end_ms: 3001",
		"past-source":       "start_ms: 10100, end_ms: 10100",
		"malformed-end":     "start_ms: 1500, end_ms: '1500'",
	} {
		t.Run(name, func(t *testing.T) {
			raw := strings.Replace(wordFile, "start_ms: 1500, end_ms: 2300", segment, 1)
			if doc, err := parseLyricsfile(raw, 10000); err != errFormat || len(doc.Lines) != 0 {
				t.Fatalf("invalid word returned lines = %#v, error = %v", doc.Lines, err)
			}
		})
	}
}

func TestLyricsfileRejectsUnsafeOrConflictingDocument(t *testing.T) {
	for _, raw := range []string{
		strings.Replace(wordFile, "'1.0'", "'2.0'", 1),
		strings.Replace(wordFile, "  title:", "  title: other\n  title:", 1),
		strings.Replace(wordFile, "  title:", "  offset_ms: 1\n  title:", 1),
		strings.Replace(wordFile, "  title:", "  instrumental: true\n  title:", 1),
		strings.Replace(wordFile, "title: 月影", "title: !private 月影", 1),
		strings.Replace(wordFile, "title: 月影", "title: &same 月影", 1),
		strings.Replace(wordFile, "start_ms: 1200, end_ms: 1400", "start_ms: 1199, end_ms: 1400", 1),
		strings.Replace(wordFile, "text: '影 '", "text: '影'", 1),
		wordFile + "---\nversion: '1.0'\n",
		wordFile + "nested: " + strings.Repeat("[", 300) + "true" + strings.Repeat("]", 300),
		wordFile + "#" + strings.Repeat("x", maxDocumentBytes),
	} {
		if _, err := parseLyricsfile(raw, 10000); err == nil {
			t.Fatal("accepted unsafe or contradictory Lyricsfile")
		}
	}
}
