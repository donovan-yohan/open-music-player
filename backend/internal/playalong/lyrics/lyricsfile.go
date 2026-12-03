package lyrics

import (
	"io"
	"strconv"
	"strings"

	"gopkg.in/yaml.v3"
)

type lyricsfile struct {
	Title, Artist, Album string
	DurationMS           int // zero when omitted
	Instrumental         bool
	Lines                []Line
}

func parseLyricsfile(raw string, duration int) (lyricsfile, error) {
	var doc lyricsfile
	if !validDocument(raw) {
		return doc, errFormat
	}
	dec := yaml.NewDecoder(strings.NewReader(raw))
	var tree, extra yaml.Node
	if dec.Decode(&tree) != nil || len(tree.Content) != 1 || dec.Decode(&extra) != io.EOF {
		return doc, errFormat
	}
	root := tree.Content[0]
	budget := (maxWords+maxLines)*8 + 100
	if root.Kind != yaml.MappingNode || !validYAML(root, 0, &budget) {
		return doc, errFormat
	}
	var ok bool
	meta := key(root, "metadata")
	if version, _ := yamlString(root, "version"); version != "1.0" || meta == nil || meta.Kind != yaml.MappingNode {
		return doc, errFormat
	}
	if doc.Title, ok = yamlString(meta, "title"); !ok || strings.TrimSpace(doc.Title) == "" {
		return lyricsfile{}, errFormat
	}
	if doc.Artist, ok = yamlString(meta, "artist"); !ok || strings.TrimSpace(doc.Artist) == "" {
		return lyricsfile{}, errFormat
	}
	if doc.Album, ok = yamlString(meta, "album"); !ok {
		return lyricsfile{}, errFormat
	}
	if doc.DurationMS, ok = yamlTime(meta, "duration_ms", 0); !ok {
		return lyricsfile{}, errFormat
	}
	if offset, ok := yamlTime(meta, "offset_ms", 0); !ok || offset != 0 {
		return lyricsfile{}, errFormat // Draft offset semantics are undefined.
	}
	if x := key(meta, "instrumental"); x != nil {
		if x.Tag != "!!bool" {
			return lyricsfile{}, errFormat
		}
		doc.Instrumental = strings.EqualFold(x.Value, "true")
	}

	rows := key(root, "lines")
	if rows != nil && (rows.Kind != yaml.SequenceNode || len(rows.Content) > maxLines) {
		return lyricsfile{}, errFormat
	}
	if doc.Instrumental {
		plain, ok := yamlString(root, "plain")
		if !ok || plain != "" || (rows != nil && len(rows.Content) != 0) {
			return lyricsfile{}, errFormat
		}
	}
	if rows == nil {
		return doc, nil
	}

	type wordTiming struct {
		words    []Word
		complete bool
	}
	lines := make([]Line, 0, len(rows.Content))
	wordsLeft := maxWords
	for _, row := range rows.Content {
		if row.Kind != yaml.MappingNode {
			return lyricsfile{}, errFormat
		}
		start, sok := yamlTime(row, "start_ms", -1)
		end, eok := yamlTime(row, "end_ms", 0)
		text, tok := yamlString(row, "text")
		if !sok || !eok || !tok || key(row, "text") == nil || !validText(text) || start < 0 || (key(row, "end_ms") != nil && end <= start) {
			return lyricsfile{}, errFormat
		}
		line := Line{StartMS: start, EndMS: end, Text: text}
		if segments := key(row, "words"); segments != nil {
			if segments.Kind != yaml.SequenceNode || len(segments.Content) > maxWordsPerLine || len(segments.Content) > wordsLeft {
				return lyricsfile{}, errFormat
			}
			wordsLeft -= len(segments.Content)
			words := wordTiming{complete: true}
			var join strings.Builder
			lastStart, lastEnd := start, start
			for _, seg := range segments.Content {
				if seg.Kind != yaml.MappingNode {
					return lyricsfile{}, errFormat
				}
				a, aok := yamlTime(seg, "start_ms", -1)
				b, bok := yamlTime(seg, "end_ms", 0)
				s, ok := yamlString(seg, "text")
				hasEnd := key(seg, "end_ms") != nil
				if !aok || !bok || !ok || s == "" || !validText(s) || a < lastStart || a >= duration || b > duration || (end != 0 && (a >= end || b > end)) || (hasEnd && b < a) {
					return lyricsfile{}, errFormat
				}
				if !hasEnd || b == a {
					words.complete = false
				}
				join.WriteString(s)
				words.words = append(words.words, Word{StartMS: a, EndMS: b, Text: s})
				lastStart, lastEnd = a, max(lastEnd, b)
			}
			if len(words.words) > 0 && join.String() != text {
				return lyricsfile{}, errFormat
			}
			if words.complete && len(words.words) > 0 {
				line.Words = words.words
				if line.EndMS == 0 {
					line.EndMS = lastEnd
				}
			}
		}
		lines = append(lines, line)
	}
	lines, err := finishLines(lines, duration)
	if err != nil {
		return lyricsfile{}, err
	}
	doc.Lines = lines
	return doc, nil
}

// Inspect the parsed node tree without expanding aliases or allowing YAML's
// implicit type conversions to decide identities or timing values.
func validYAML(node *yaml.Node, depth int, budget *int) bool {
	*budget--
	if *budget < 0 || depth > 12 || node.Anchor != "" || node.Alias != nil || node.Style&yaml.TaggedStyle != 0 {
		return false
	}
	switch node.Kind {
	case yaml.ScalarNode:
		return node.Tag == "!!str" || node.Tag == "!!int" || node.Tag == "!!bool" || node.Tag == "!!null"
	case yaml.SequenceNode:
		if node.Tag != "!!seq" || len(node.Content) > maxLines {
			return false
		}
	case yaml.MappingNode:
		if node.Tag != "!!map" || len(node.Content) > 64 {
			return false
		}
		seen := make(map[string]bool, len(node.Content)/2)
		for i := 0; i < len(node.Content); i += 2 {
			key := node.Content[i]
			if key.Kind != yaml.ScalarNode || key.Tag != "!!str" || seen[key.Value] {
				return false
			}
			seen[key.Value] = true
		}
	default:
		return false
	}
	for _, child := range node.Content {
		if !validYAML(child, depth+1, budget) {
			return false
		}
	}
	return true
}

func key(node *yaml.Node, name string) *yaml.Node {
	for i := 0; i < len(node.Content); i += 2 {
		if node.Content[i].Value == name {
			return node.Content[i+1]
		}
	}
	return nil
}

func yamlString(node *yaml.Node, name string) (string, bool) {
	v := key(node, name)
	if v == nil {
		return "", true
	}
	return v.Value, v.Tag == "!!str"
}

func yamlTime(node *yaml.Node, name string, missing int) (int, bool) {
	v := key(node, name)
	if v == nil {
		return missing, true
	}
	n, err := strconv.Atoi(v.Value)
	return n, v.Tag == "!!int" && err == nil && n >= 0 && n <= maxDurationMS
}
