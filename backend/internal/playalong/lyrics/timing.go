package lyrics

import (
	"slices"
	"sort"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"
)

const (
	maxDurationMS    = 3_600_000
	maxDocumentBytes = 256 << 10
	maxLines         = 512
	maxWords         = 4096
	maxWordsPerLine  = 160
	maxTextBytes     = 2048
)

func validDocument(text string) bool {
	return len(text) <= maxDocumentBytes && utf8.ValidString(text)
}

func validText(text string) bool {
	return len(text) <= maxTextBytes && strings.IndexFunc(text, func(r rune) bool {
		return unicode.IsControl(r) && r != '\n' && r != '\t'
	}) < 0
}

// finishLines derives display ends only for start-only lines. A blank timed
// marker can clear the prior line, but is not itself displayed. Nothing here
// infers word timing or changes an explicit provider end.
func finishLines(lines []Line, duration int) ([]Line, error) {
	if len(lines) > maxLines || duration < 1 || duration > maxDurationMS {
		return nil, errFormat
	}
	// An out-of-source clear marker cannot end a displayed line. Only discard
	// start-only blanks; explicit intervals and textual cues remain strict.
	lines = slices.DeleteFunc(lines, func(line Line) bool {
		return line.StartMS > duration && line.EndMS == 0 && validText(line.Text) && strings.TrimSpace(line.Text) == ""
	})
	sort.SliceStable(lines, func(i, j int) bool { return lines[i].StartMS < lines[j].StartMS })
	out := lines[:0]
	for i := 0; i < len(lines); {
		j := i + 1
		for j < len(lines) && lines[j].StartMS == lines[i].StartMS {
			j++
		}
		next := duration
		if j < len(lines) {
			next = lines[j].StartMS
		}
		for _, line := range lines[i:j] {
			if !validText(line.Text) || line.StartMS < 0 || line.StartMS > duration || line.EndMS > duration || (line.EndMS != 0 && line.EndMS <= line.StartMS) {
				return nil, errFormat
			}
			if strings.TrimSpace(line.Text) == "" {
				continue
			}
			if line.EndMS == 0 {
				line.EndMS = next
			}
			if line.EndMS <= line.StartMS || line.EndMS > duration {
				return nil, errFormat
			}
			out = append(out, line)
		}
		i = j
	}
	if len(out) == 0 {
		return nil, nil
	}
	return out, nil
}

func fidelity(lines []Line) string {
	for _, line := range lines {
		if len(line.Words) == 0 {
			for i := range lines {
				lines[i].Words = nil
			}
			return "line"
		}
	}
	return "word"
}

// AMLL clock or seconds time, or LRC mm:ss with optional centi/millisecond
// precision. No frame rates, ticks, signed values or floating point parsing.
func parseTime(s string, lrc bool) (int, bool) {
	if len(s) == 0 || len(s) > 16 {
		return 0, false
	}
	if !lrc {
		s = strings.TrimSuffix(s, "s")
	} else if strings.Count(s, ":") == 2 {
		i := strings.LastIndexByte(s, ':')
		s = s[:i] + "." + s[i+1:]
	}
	parts := strings.Split(s, ":")
	if (lrc && len(parts) != 2) || len(parts) > 3 {
		return 0, false
	}
	ms := 0
	for i, part := range parts {
		last := i == len(parts)-1
		whole, fraction, hasFraction := strings.Cut(part, ".")
		v, ok := digits(whole, 4)
		if whole == "" && hasFraction && len(parts) == 1 && !lrc {
			ok = true
		}
		if !ok || (!last && hasFraction) || (i > 0 && (len(whole) != 2 || v > 59)) {
			return 0, false
		}
		ms = ms*60 + v
		if !last {
			continue
		}
		if ms > maxDurationMS/1000 {
			return 0, false
		}
		ms *= 1000
		if hasFraction {
			f, ok := digits(fraction, 3)
			if !ok {
				return 0, false
			}
			ms += f * [...]int{0, 100, 10, 1}[len(fraction)]
		}
	}
	return ms, ms <= maxDurationMS
}

func digits(s string, maxLen int) (int, bool) {
	if len(s) == 0 || len(s) > maxLen || strings.IndexFunc(s, func(r rune) bool { return r < '0' || r > '9' }) >= 0 {
		return 0, false
	}
	n, err := strconv.Atoi(s)
	return n, err == nil
}
