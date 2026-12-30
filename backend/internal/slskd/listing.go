package slskd

import (
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"

	"golang.org/x/text/unicode/norm"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/textfold"
)

// Listing contains comparable audio facts, never a peer or file locator.
type Listing struct {
	Format       string `json:"format"`
	SizeBytes    int64  `json:"sizeBytes"`
	DurationMS   int    `json:"durationMs,omitempty"`
	BitrateKbps  int    `json:"bitrateKbps,omitempty"`
	BitDepth     int    `json:"bitDepth,omitempty"`
	SampleRateHz int    `json:"sampleRateHz,omitempty"`
}

type response struct{ Files []file }
type file struct {
	Filename, Extension                   string
	Size                                  int64
	Length, BitRate, BitDepth, SampleRate int
	IsLocked                              bool
}

const (
	responseLimit = 50
	fileLimit     = 200
	listingLimit  = 24
)

var unsafeText = regexp.MustCompile(`(?i)[<>@=/\\*|]|%[a-f0-9]{2}|www\.|(?:https?|magnet|mailto|ftp|javascript|data|file|urn):|` +
	`\b(?:authorization|bearer|api[ _-]?key|pass[ _-]?key|password|token|secret|cookie|btih|btmh)\b|[a-z0-9_-]{32,}|` +
	`\.(?:com|net|org|io|test|example|invalid|local)\b|(?:\d{1,3}\.){3}\d{1,3}|[a-z0-9.\]]:\d{2,5}\b`)

// Eligible accepts public catalog recordings without a separate version qualifier.
func Eligible(song catalog.Record) bool {
	return song.Kind == catalog.Song && !song.Deleted && catalog.ValidID(song.MBID) && song.Version == "" &&
		song.DurationMS >= 0 && song.DurationMS <= 86400000 && known(song.Artist) && known(song.Title)
}

func known(value string) bool {
	if len(value) > 256 || strings.ContainsFunc(value, func(r rune) bool { return !unicode.IsPrint(r) || r == utf8.RuneError }) ||
		unsafeText.MatchString(norm.NFKC.String(value)) {
		return false
	}
	switch textfold.Words(value) {
	case "", "unknown", "unknown artist", "unknown title", "unknown track", "no artist", "various artists", "anonymous", "untitled", "uncredited":
		return false
	}
	return true
}

func listings(song catalog.Record, responses []response) ([]Listing, bool) {
	out := []Listing{}
	seen := make(map[Listing]bool)
	artist, title := textfold.Words(song.Artist), textfold.Words(song.Title)
	album := ""
	if len(song.Album) <= 256 {
		album = textfold.Words(song.Album)
	}
	partial := len(responses) >= responseLimit
	count := 0
	for _, r := range responses[:min(len(responses), responseLimit)] {
		for _, f := range r.Files {
			count++
			if count > fileLimit {
				return out, true
			}
			if f.IsLocked || len(f.Filename) > 2048 {
				continue
			}
			stem, ext, ok := cutExtension(f.Filename)
			if !ok || f.Extension != "" && !strings.EqualFold(ext, f.Extension) || !matches(stem, artist, title, album) {
				continue
			}
			if f.Size <= 0 || f.Size > 1<<40 || f.Length < 0 || f.Length > 86400 ||
				f.BitRate < 0 || f.BitRate > 20000 || f.BitDepth < 0 || f.BitDepth > 64 || f.SampleRate < 0 || f.SampleRate > 768000 {
				partial = true
				continue
			}
			// Peer lengths have whole-second precision. Allow for rounding and encoder padding.
			duration := f.Length * 1000
			if delta := duration - song.DurationMS; duration != 0 && song.DurationMS != 0 && (delta < -2000 || delta > 2000) {
				continue
			}
			item := Listing{
				Format: ext, SizeBytes: f.Size, DurationMS: duration,
				BitrateKbps: f.BitRate, BitDepth: f.BitDepth, SampleRateHz: f.SampleRate,
			}
			if !seen[item] {
				if len(out) == listingLimit {
					return out, true
				}
				seen[item] = true
				out = append(out, item)
			}
		}
	}
	return out, partial || count >= fileLimit
}

func cutExtension(name string) (string, string, bool) {
	if i := strings.LastIndexByte(name, '.'); i > 0 {
		switch ext := strings.ToLower(name[i+1:]); ext {
		case "flac", "mp3", "opus", "ogg", "wav", "m4a", "aac", "alac", "aiff":
			return name[:i], ext, true
		}
	}
	return "", "", false
}

var trackNumber = regexp.MustCompile(`^[0-9]{1,3} `)
var otherVersion = regexp.MustCompile(`\b(live|remix|remixes|instrumental|karaoke|acoustic|demo|cover|covers|edit|bootleg)\b`)

func matches(stem, artist, title, album string) bool {
	parts := strings.Split(strings.ReplaceAll(stem, `\`, "/"), "/")
	n := len(parts) - 1
	key := textfold.Words(parts[n])
	parent, grandparent := "", ""
	if n > 0 {
		parent = textfold.Words(parts[n-1])
	}
	if n > 1 {
		grandparent = textfold.Words(parts[n-2])
	}
	if parent != artist && otherVersion.MatchString(parent) || grandparent != artist && otherVersion.MatchString(grandparent) {
		return false
	}
	for _, name := range []string{key, trackNumber.ReplaceAllString(key, "")} {
		if rest, ok := strings.CutPrefix(name, artist+" "); ok && (rest == title || trackNumber.ReplaceAllString(rest, "") == title) {
			return true
		}
		if name == title && (parent == artist || grandparent == artist && parent != "" && (album == "" || parent == album)) {
			return true
		}
	}
	return false
}
