package lyrics

import (
	"encoding/xml"
	"io"
	"strings"
)

const (
	ttmlNS           = "http://www.w3.org/ns/ttml"
	ttmlMetadataNS   = ttmlNS + "#metadata"
	ttmlParameterNS  = ttmlNS + "#parameter"
	itunesNS         = "http://itunes.apple.com/lyric-ttml-extensions"
	itunesInternalNS = "http://music.apple.com/lyric-ttml-internal"
	xmlNS            = "http://www.w3.org/XML/1998/namespace"
)

type xmlFrame struct {
	kind     string
	preserve bool
}

type ttmlCue struct {
	Line
	text, segment strings.Builder
	space         string
	timedSegment  bool
	start, end    int
	incomplete    bool
}

// AMLL/Apple lyric times are on the media timeline, including span and
// paragraph timestamps nested within section divs. This deliberately does not
// implement the general TTML timing/layout model or expose metadata/auxiliary
// content to the renderer. The body's explicit duration is independent of
// the last sung word and may be absent.
func parseTTML(raw string, sourceDuration int) ([]Line, int, error) {
	if !validDocument(raw) {
		return nil, 0, errFormat
	}
	dec := xml.NewDecoder(strings.NewReader(strings.TrimPrefix(raw, "\ufeff")))
	var stack []xmlFrame
	var lines []Line
	var cue ttmlCue
	var hasRoot, hasHead, hasBody, lineMode bool
	var duration, words int
	for tokens := 0; tokens < 32768; tokens++ {
		tok, err := dec.Token()
		if err == io.EOF && hasBody && len(stack) == 0 {
			lines, err = finishLines(lines, sourceDuration)
			return lines, duration, err
		}
		if err != nil {
			break
		}
		var parent xmlFrame
		if len(stack) > 0 {
			parent = stack[len(stack)-1]
		}
		switch el := tok.(type) {
		case xml.StartElement:
			if len(stack) >= 24 || !validXMLAttrs(el.Attr) {
				return nil, 0, errFormat
			}
			frame := xmlFrame{kind: el.Name.Local, preserve: parent.preserve}
			if parent.kind == "skip" {
				frame.kind = "skip"
				stack = append(stack, frame)
				continue
			}
			if el.Name.Space != ttmlNS || !ttmlMediaTimeline(el.Attr) {
				return nil, 0, errFormat
			}
			switch xmlAttr(el.Attr, xmlNS, "space") {
			case "preserve":
				frame.preserve = true
			case "default":
				frame.preserve = false
			case "":
			default:
				return nil, 0, errFormat
			}
			switch frame.kind {
			case "tt":
				if parent.kind != "" || hasRoot || !ttmlNoTiming(el.Attr) {
					return nil, 0, errFormat
				}
				hasRoot = true
				mode := xmlAttr(el.Attr, itunesNS, "timing")
				if internal := xmlAttr(el.Attr, itunesInternalNS, "timing"); internal != "" {
					if mode != "" && mode != internal {
						return nil, 0, errFormat
					}
					mode = internal
				}
				switch mode {
				case "Line":
					lineMode = true
				case "", "Word":
				default:
					return nil, 0, errFormat
				}
			case "head":
				if parent.kind != "tt" || hasHead || hasBody {
					return nil, 0, errFormat
				}
				hasHead, frame.kind = true, "skip"
			case "body":
				if parent.kind != "tt" || hasBody || hasXMLAttr(el.Attr, "", "begin") || hasXMLAttr(el.Attr, "", "end") {
					return nil, 0, errFormat
				}
				hasBody = true
				if hasXMLAttr(el.Attr, "", "dur") {
					var ok bool
					duration, ok = parseTime(xmlAttr(el.Attr, "", "dur"), false)
					if !ok || duration == 0 {
						return nil, 0, errFormat
					}
				}
			case "div":
				if parent.kind != "body" && parent.kind != "div" {
					return nil, 0, errFormat
				}
				// Section timing is descriptive in this format, not a new clock.
				if !ttmlNoTiming(el.Attr) {
					if _, _, ok := ttmlInterval(el.Attr, false); !ok {
						return nil, 0, errFormat
					}
				}
			case "p":
				if (parent.kind != "body" && parent.kind != "div") || len(lines) >= maxLines {
					return nil, 0, errFormat
				}
				start, end, ok := ttmlInterval(el.Attr, false)
				if !ok || (duration != 0 && end > duration) {
					return nil, 0, errFormat
				}
				cue = ttmlCue{Line: Line{StartMS: start, EndMS: end}}
			case "span":
				if parent.kind != "p" && parent.kind != "span" {
					return nil, 0, errFormat
				}
				switch xmlAttr(el.Attr, ttmlMetadataNS, "role") {
				case "x-bg", "x-roman", "x-translation":
					frame.kind = "skip"
				case "":
					if parent.kind == "span" {
						return nil, 0, errFormat
					}
					cue.segment.Reset()
					cue.timedSegment = !ttmlNoTiming(el.Attr)
					if cue.timedSegment {
						start, end, ok := ttmlInterval(el.Attr, true)
						// AMLL permits zero-duration whitespace with a 0–0
						// placeholder outside the paragraph. Validate text on close.
						if !ok || (end != 0 && start < cue.StartMS) || end > cue.EndMS {
							return nil, 0, errFormat
						}
						if end > start {
							if (len(cue.Words) != 0 && start < cue.Words[len(cue.Words)-1].StartMS) || words >= maxWords || len(cue.Words) >= maxWordsPerLine {
								return nil, 0, errFormat
							}
							words++
						}
						cue.start, cue.end = start, end
					}
				default:
					return nil, 0, errFormat
				}
			default:
				return nil, 0, errFormat
			}
			stack = append(stack, frame)
		case xml.EndElement:
			if len(stack) == 0 {
				return nil, 0, errFormat
			}
			stack = stack[:len(stack)-1]
			switch parent.kind {
			case "span":
				s := cue.segment.String()
				if cue.zeroDurationSpan() {
					if s == "" || strings.TrimSpace(s) != "" {
						return nil, 0, errFormat
					}
					cue.untimedText(s)
				} else if cue.timedSegment {
					if strings.TrimSpace(s) == "" {
						return nil, 0, errFormat
					}
					cue.Words = append(cue.Words, Word{StartMS: cue.start, EndMS: cue.end, Text: cue.space + s})
					cue.space = ""
				} else {
					cue.untimedText(s)
				}
			case "p":
				cue.Text = cue.text.String()
				if cue.incomplete || lineMode {
					cue.Words = nil
				}
				lines = append(lines, cue.Line)
			}
		case xml.CharData:
			if parent.kind == "skip" {
				continue
			}
			s := string(el)
			space := strings.TrimSpace(s) == ""
			if parent.kind == "p" || parent.kind == "span" {
				if space && !parent.preserve && strings.ContainsAny(s, "\r\n") && (parent.kind != "span" || !cue.zeroDurationSpan()) {
					continue
				}
				if cue.text.Len()+len(s) > maxTextBytes {
					return nil, 0, errFormat
				}
				cue.text.WriteString(s)
				if parent.kind == "span" {
					cue.segment.WriteString(s)
				} else {
					cue.untimedText(s)
				}
			} else if !space {
				return nil, 0, errFormat
			}
		case xml.ProcInst:
			if el.Target != "xml" || tokens != 0 {
				return nil, 0, errFormat
			}
		case xml.Directive:
			return nil, 0, errFormat
		case xml.Comment:
			// Comments are not lyric text.
		default:
			return nil, 0, errFormat
		}
	}
	return nil, 0, errFormat
}

func (cue *ttmlCue) zeroDurationSpan() bool { return cue.timedSegment && cue.start == cue.end }

func (cue *ttmlCue) untimedText(s string) {
	if strings.TrimSpace(s) != "" {
		cue.incomplete = true
		return
	}
	if len(cue.Words) == 0 {
		cue.space += s
		return
	}
	cue.Words[len(cue.Words)-1].Text += s
}

func ttmlMediaTimeline(attrs []xml.Attr) bool {
	for _, a := range attrs {
		if (a.Name.Space == "" && a.Name.Local == "timeContainer" && a.Value != "par") ||
			(a.Name.Space == ttmlParameterNS && a.Name.Local == "timeBase" && a.Value != "media") {
			return false
		}
	}
	return true
}

func ttmlNoTiming(attrs []xml.Attr) bool {
	return !hasXMLAttr(attrs, "", "begin") && !hasXMLAttr(attrs, "", "end") && !hasXMLAttr(attrs, "", "dur")
}

func ttmlInterval(attrs []xml.Attr, allowZero bool) (int, int, bool) {
	start, ok := parseTime(xmlAttr(attrs, "", "begin"), false)
	if !ok {
		return 0, 0, false
	}
	end, hasEnd := parseTime(xmlAttr(attrs, "", "end"), false)
	if !hasEnd && hasXMLAttr(attrs, "", "end") {
		return 0, 0, false
	}
	if hasXMLAttr(attrs, "", "dur") {
		dur, ok := parseTime(xmlAttr(attrs, "", "dur"), false)
		if !ok || (hasEnd && start+dur != end) {
			return 0, 0, false
		}
		end = start + dur
	} else if !hasEnd {
		return 0, 0, false
	}
	return start, end, (end > start || (allowZero && end == start)) && end <= maxDurationMS
}

func validXMLAttrs(attrs []xml.Attr) bool {
	if len(attrs) > 24 {
		return false
	}
	for i, a := range attrs {
		if len(a.Value) > maxTextBytes {
			return false
		}
		for _, prior := range attrs[:i] {
			if a.Name == prior.Name {
				return false
			}
		}
	}
	return true
}

func xmlAttr(attrs []xml.Attr, space, name string) string {
	for _, a := range attrs {
		if a.Name.Space == space && a.Name.Local == name {
			return a.Value
		}
	}
	return ""
}

func hasXMLAttr(attrs []xml.Attr, space, name string) bool {
	for _, a := range attrs {
		if a.Name.Space == space && a.Name.Local == name {
			return true
		}
	}
	return false
}
