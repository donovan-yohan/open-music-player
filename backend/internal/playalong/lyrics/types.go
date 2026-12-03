// Package lyrics resolves bounded, source-relative lyric candidates. A provider
// identity match never attests audible alignment to the playable source.
package lyrics

import "errors"

var (
	ErrNotFound    = errors.New("no compatible timed lyrics found")
	ErrUnavailable = errors.New("lyrics provider unavailable")
	errFormat      = errors.New("invalid lyric format")
)

// Request contains source-native metadata and the playable source duration, not
// a catalog duration. Verified applies to the exact MusicBrainz recording link;
// callers must separately authorize metadata egress before Resolve.
type Request struct {
	Title, Artist, Album, Version, RecordingID string
	DurationMS                                 int
	Verified                                   bool
}

// Track is a lyric candidate. Text and timed segments are plain text, not HTML.
// An explicit instrumental has empty timing and a non-nil empty Lines slice.
type Track struct {
	Provider     string `json:"provider"`
	ProviderID   string `json:"provider_id"`
	Match        string `json:"match"`
	Timing       string `json:"timing,omitempty"`
	Instrumental bool   `json:"instrumental,omitempty"`
	Lines        []Line `json:"lines"`
}

type Line struct {
	StartMS int    `json:"start_ms"`
	EndMS   int    `json:"end_ms"`
	Text    string `json:"text"`
	Words   []Word `json:"words,omitempty"`
}

// Word is a provider timed segment, which may be a syllable, not a whole word.
type Word struct {
	StartMS int    `json:"start_ms"`
	EndMS   int    `json:"end_ms"`
	Text    string `json:"text"`
}
