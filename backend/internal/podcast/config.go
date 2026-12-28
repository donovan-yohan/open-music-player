package podcast

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"
)

var (
	invalidConfig = errors.New("SOUNDQ_SOURCES must be a JSON array of up to 12 distinct public RSS sources")
	sourceName    = regexp.MustCompile(`^[a-z0-9][a-z0-9_-]{0,63}$`)
)

// Parse the entire operator-owned list before allowing any outbound requests.
// Diagnostics must not echo URLs, including credentials in a rejected entry.
func sourcesFromJSON(raw string) ([]Source, error) {
	if strings.TrimSpace(raw) == "" {
		return nil, nil
	}
	d := json.NewDecoder(strings.NewReader(raw))
	if len(raw) > 64<<10 || !utf8.ValidString(raw) || !delim(d, '[') {
		return nil, invalidConfig
	}
	var list []Source
	ids, urls := make(map[string]bool), make(map[string]bool)
	for d.More() {
		var s Source
		if len(list) == 12 || !decodeSource(d, &s) || ids[s.ID] || urls[s.URL] {
			return nil, fmt.Errorf("%w (entry %d)", invalidConfig, len(list)+1)
		}
		ids[s.ID], urls[s.URL] = true, true
		list = append(list, s)
	}
	if !delim(d, ']') {
		return nil, invalidConfig
	}
	if _, err := d.Token(); err != io.EOF {
		return nil, invalidConfig
	}
	return list, nil
}

func delim(d *json.Decoder, want json.Delim) bool {
	token, err := d.Token()
	return err == nil && token == want
}

func decodeSource(d *json.Decoder, s *Source) bool {
	if !delim(d, '{') {
		return false
	}
	fields := map[string]any{"type": &s.Type, "id": &s.ID, "url": &s.URL, "aliases": &s.Aliases}
	for d.More() {
		key, err := d.Token()
		name, ok := key.(string)
		if err != nil || !ok || fields[name] == nil || d.Decode(fields[name]) != nil {
			return false
		}
		delete(fields, name)
	}
	feed := parsePublicURL(s.URL, false)
	if !delim(d, '}') || s.Type != "rss" || !sourceName.MatchString(s.ID) || feed == nil || len(s.Aliases) > 16 {
		return false
	}
	s.URL = feed.String()
	for _, alias := range s.Aliases {
		if len(alias) > 128 || strings.TrimSpace(alias) == "" || strings.IndexFunc(alias, unicode.IsControl) >= 0 {
			return false
		}
	}
	return true
}
