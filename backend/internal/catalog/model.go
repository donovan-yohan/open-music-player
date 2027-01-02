// Package catalog describes public music metadata. A recording is not an upload,
// a license to play it, or a user's choice to keep it.
package catalog

import (
	"errors"
	"fmt"
	"time"

	"github.com/google/uuid"
)

const (
	Song   = "song"
	Album  = "album"
	Artist = "artist"
)

var (
	ErrInvalid     = errors.New("invalid catalog request")
	ErrUnavailable = errors.New("catalog unavailable")
	ErrUnpublished = fmt.Errorf("%w: no publication", ErrUnavailable)
	ErrNotFound    = errors.New("catalog item unavailable")
	ErrChanged     = errors.New("catalog selection changed")
)

func ValidID(id string) bool {
	value, err := uuid.Parse(id)
	return err == nil && value != uuid.Nil && value.String() == id
}

// Identity is keyed by (kind, MBID): recording, release group, or artist.
// A release track is an appearance of a recording, not a new recording.
type Identity struct {
	Kind        string   `json:"kind"`
	MBID        string   `json:"mbid"`
	Title       string   `json:"title,omitempty"`
	Artist      string   `json:"artist,omitempty"`
	ArtistMBIDs []string `json:"artistMbids,omitempty"`
	Album       string   `json:"album,omitempty"`
	AlbumMBID   string   `json:"albumMbid,omitempty"`
	Version     string   `json:"version,omitempty"`
	DurationMS  int      `json:"durationMs,omitempty"`
	ReleaseDate string   `json:"releaseDate,omitempty"`
}

// Record is upstream evidence, never the authenticated search response.
type Record struct {
	Identity
	Aliases      []string `json:"aliases,omitempty"`
	Credits      []string `json:"credits,omitempty"`
	AlbumMBIDs   []string `json:"albumMbids,omitempty"`
	RelatedMBIDs []string `json:"relatedMbids,omitempty"`
	SourceURLs   []string `json:"sourceUrls,omitempty"`
	Weight       int      `json:"weight,omitempty"`
	Deleted      bool     `json:"deleted,omitempty"`
	ReleaseType  string   `json:"-"` // of an album, when the provider or the metadata file said so in passing
}

type Entry struct {
	Identity
	IndexRef string `json:"indexRef,omitempty"` // selected row in a sealed metadata snapshot, never a grant
	TrackID  int64  `json:"trackId,omitempty"`  // present only in this account's Library
	SourceID string `json:"sourceId,omitempty"` // an authorized full stream, never an upload match
	CanSave  bool   `json:"canSave"`
	Reason   string `json:"reason,omitempty"`

	ReleaseType string `json:"-"` // of an album, when it came with the row
}

type Revision struct {
	Sequence int64     `json:"sequence"`
	AsOf     time.Time `json:"asOf"`
}

type Page struct {
	Revision
	Results       []Entry `json:"results"`
	HasMore       bool    `json:"hasMore"`
	OffersEnabled bool    `json:"offersEnabled,omitempty"`
	Match         string  `json:"-"` // how well the leading result of the whole search fits
}

// MaxOffset is the last place a page may start.
const MaxOffset = 200

type Search struct {
	Text, Kind, ArtistMBID, AlbumMBID string
	Limit, Offset                     int
	Releases                          bool
	WidestFirst                       bool // list an artist by how widely issued the work is, not by date
}

type Recommendation struct {
	Mode         string   `json:"mode"`
	PlaylistID   int64    `json:"playlistId,omitempty"`
	SeedTrackIDs []int64  `json:"seedTrackIds,omitempty"`
	SeedMBID     string   `json:"seedMbid,omitempty"`
	ExcludeMBIDs []string `json:"excludeMbids,omitempty"`
	Limit        int      `json:"limit,omitempty"`
}

// CopyAudio describes one stored copy, not the recording or a provider listing.
type CopyAudio struct {
	Format       string `json:"format,omitempty"`
	Origin       string `json:"origin,omitempty"`
	SizeBytes    int64  `json:"sizeBytes,omitempty"`
	DurationMS   int    `json:"durationMs,omitempty"`
	BitrateKbps  int    `json:"bitrateKbps,omitempty"`
	SampleRateHz int    `json:"sampleRateHz,omitempty"`
}

type Source struct {
	Audio       *CopyAudio `json:"audio,omitempty"`
	UploadTitle string     `json:"uploadTitle,omitempty"`
	Uploader    string     `json:"uploader,omitempty"`
	DurationMS  int        `json:"durationMs,omitempty"`
	SourceID    string     `json:"sourceId"`
	Provider    string     `json:"provider"`
	Match       string     `json:"match"`
	URL         string     `json:"url,omitempty"`
	TrackID     int64      `json:"trackId,omitempty"`
	CanSave     bool       `json:"canSave"`
}

// HiddenSource carries display and exact Undo identity, not a playable URL.
type HiddenSource struct {
	SourceID    string `json:"sourceId"`
	RejectionID string `json:"rejectionId"`
	Label       string `json:"label"`
}

type Sources struct {
	SoulseekSearchID string         `json:"soulseekSearchId,omitempty"`
	HiddenSources    []HiddenSource `json:"hiddenSources"`
	Recording        Entry          `json:"recording"`
	Sources          []Source       `json:"sources"`
	Partial          bool           `json:"partial"`
}

type Save struct {
	Like       bool   `json:"like,omitempty"`
	SourceID   string `json:"sourceId,omitempty"`
	TrackID    int64  `json:"trackId,omitempty"`
	PlaylistID int64  `json:"playlistId,omitempty"`
}

type Receipt struct {
	Liked      bool   `json:"liked,omitempty"`
	MBID       string `json:"mbid"`
	TrackID    int64  `json:"trackId"`
	PlaylistID int64  `json:"playlistId,omitempty"`
	Saved      bool   `json:"saved"`
	Added      bool   `json:"added"`
}
