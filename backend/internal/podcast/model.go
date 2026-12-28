// Package podcast indexes public shows configured by the server operator.
// Episodes are not music recordings, import decisions, or Library memberships.
package podcast

import "time"

type Source struct {
	Type    string   `json:"type"`
	ID      string   `json:"id"`
	URL     string   `json:"url"`
	Aliases []string `json:"aliases,omitempty"`
}

// A published Show and its Episodes are immutable until the next good refresh.
type Show struct {
	ID       string
	Title    string
	Aliases  []string
	Episodes []Episode
}

// Only opaque IDs may be used to request artwork or audio. Keep the original
// URLs, publisher identifiers and full search text inside the server.
type Episode struct {
	ID          string    `json:"id"`
	ShowID      string    `json:"showId"`
	Show        string    `json:"show"`
	Title       string    `json:"title"`
	PublishedAt time.Time `json:"publishedAt"`
	Date        string    `json:"date"`
	MediaType   string    `json:"mediaType"`
	DurationMS  int64     `json:"durationMs,omitempty"`
	SizeBytes   int64     `json:"sizeBytes,omitempty"`
	Summary     string    `json:"summary,omitempty"`
	HasArtwork  bool      `json:"hasArtwork"`
	PageURL     string    `json:"pageUrl,omitempty"`
	AudioURL    string    `json:"-"`
	ArtworkURL  string    `json:"-"`

	titleWords string
	noteWords  string
}

type Page struct {
	Enabled   bool      `json:"enabled"`
	Partial   bool      `json:"partial"`
	Results   []Episode `json:"results"`
	HasMore   bool      `json:"hasMore"`
	Period    string    `json:"period,omitempty"`
	ShowMatch bool      `json:"showMatch,omitempty"`
}
