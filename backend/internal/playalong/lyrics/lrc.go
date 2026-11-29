package lyrics

import (
	"regexp"
	"strconv"
	"strings"
)

var (
	lrcTime       = regexp.MustCompile(`^\[([0-9]{1,3}:[0-9]{2}(?:[.:][0-9]{1,3})?)\]`)
	lrcInlineTime = regexp.MustCompile(`<([0-9]{1,3}:[0-9]{2}(?:[.:][0-9]{1,3})?)>`)
	lrcHeader     = regexp.MustCompile(`^\[([A-Za-z#]+):(.*)\]$`)
)

func parseLRC(raw string, duration int) ([]Line, error) {
	if !validDocument(raw) {
		return nil, errFormat
	}
	var lines []Line
	var offset int
	var hasOffset bool
	for row := range strings.SplitSeq(strings.TrimPrefix(raw, "\ufeff"), "\n") {
		row = strings.TrimSpace(row)
		if row == "" {
			continue
		}
		first := len(lines)
		for {
			match := lrcTime.FindStringSubmatch(row)
			if match == nil {
				break
			}
			start, ok := parseTime(match[1], true)
			if !ok || len(lines) == maxLines {
				return nil, errFormat
			}
			lines = append(lines, Line{StartMS: start})
			row = row[len(match[0]):]
		}
		if first == len(lines) {
			match := lrcHeader.FindStringSubmatch(row)
			if match == nil {
				return nil, errFormat
			}
			if strings.EqualFold(match[1], "offset") {
				value, err := strconv.Atoi(strings.TrimSpace(match[2]))
				if err != nil || hasOffset || value < -maxDurationMS || value > maxDurationMS {
					return nil, errFormat
				}
				offset, hasOffset = value, true
			}
			continue
		}
		// Enhanced LRC timestamp syntax is not rendered as text or promoted
		// to word fidelity here; LRCLIB provides Lyricsfile for segment sync.
		text := strings.TrimSpace(lrcInlineTime.ReplaceAllString(row, ""))
		for i := first; i < len(lines); i++ {
			lines[i].Text = text
		}
	}
	for i := range lines {
		lines[i].StartMS -= offset // Positive LRC offsets show lyrics sooner.
	}
	return finishLines(lines, duration)
}
