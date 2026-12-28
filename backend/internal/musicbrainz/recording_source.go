package musicbrainz

import (
	"context"
	"encoding/json"
	"fmt"
	"net/url"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/validators"
)

const (
	recordingSourceTimeout  = 5 * time.Second
	recordingSourceMaxBytes = 256 << 10
	recordingSourceMaxURL   = 2048
	recordingSourceMaxLinks = 32
	// MusicBrainz recording-to-URL "free streaming" relation (not the
	// release/artist variants). Its optional "video" attribute is not audio.
	freeRecordingStream = "7e41ef12-a124-4324-afdb-fdbae687a89c"
	// Recording-to-URL "streaming" is evidence for a link, not free access.
	recordingStream = "b5f3058a-666c-406f-aafb-f9249fc7b122"
)

type recordingSourceReadKey struct{}

func recordingSourceRead(ctx context.Context) bool {
	return ctx.Value(recordingSourceReadKey{}) == true
}

// RecordingSource includes distinct, direct audio links in relationship order.
// URLs is for deliberate external opening. The legacy URL requires exactly
// one distinct free streaming link. Neither field grants playback.
type RecordingSource struct {
	URL      *string
	URLs     []string
	Audio    bool // MusicBrainz attests an audio recording, not a video.
	Title    string
	Artists  []string // Credited names in order.
	LengthMs int
	// Version is the catalog's note on which take this is, such as "live" or
	// "remix". Style guidance keeps it out of the title.
	Version string
}

// GetRecordingSource reads the exact recording without opening any linked URL.
func (c *Client) GetRecordingSource(ctx context.Context, id uuid.UUID) (*RecordingSource, error) {
	if id == uuid.Nil {
		return nil, fmt.Errorf("recording ID is required")
	}
	ctx, cancel := context.WithTimeout(ctx, recordingSourceTimeout)
	defer cancel()
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	ctx = context.WithValue(ctx, recordingSourceReadKey{}, true)
	mbID := id.String()
	// This deadline-bound read shares concurrent provider work, but skips the
	// Redis cache, whose socket deadlines are independent of the caller's.
	body, err := c.doRequest(ctx, baseURL+"/recording/"+mbID+"?fmt=json&inc=url-rels+artist-credits")
	if err != nil {
		return nil, err
	}
	source, err := selectRecordingSource(body, mbID)
	if err != nil {
		return nil, err
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	return source, nil
}

func selectRecordingSource(body []byte, mbID string) (*RecordingSource, error) {
	var recording struct {
		ID           string `json:"id"`
		Video        *bool  `json:"video"`
		Title        string `json:"title"`
		Length       int    `json:"length"`
		Version      string `json:"disambiguation"`
		ArtistCredit []struct {
			Name string `json:"name"`
		} `json:"artist-credit"`
		Relations []struct {
			TypeID     string   `json:"type-id"`
			TargetType string   `json:"target-type"`
			Direction  string   `json:"direction"`
			Attributes []string `json:"attributes"`
			Ended      bool     `json:"ended"`
			URL        struct {
				Resource string `json:"resource"`
			} `json:"url"`
		} `json:"relations"`
	}
	if err := json.Unmarshal(body, &recording); err != nil {
		return nil, fmt.Errorf("invalid recording source response: %w", err)
	}
	if recording.ID != mbID {
		return nil, fmt.Errorf("recording source response did not match the requested ID")
	}
	if recording.Relations == nil {
		return nil, fmt.Errorf("recording source response did not contain URL relationships")
	}
	result := &RecordingSource{
		Title: recording.Title, LengthMs: recording.Length,
		Version: strings.TrimSpace(recording.Version),
		Audio:   recording.Video != nil && !*recording.Video,
	}
	for _, credit := range recording.ArtistCredit {
		result.Artists = append(result.Artists, credit.Name)
	}
	// MusicBrainz treats video recordings as distinct, even for identical audio.
	if !result.Audio {
		return result, nil
	}
	seen := make(map[string]bool)
	var free string
	var ambiguous bool
	for _, rel := range recording.Relations {
		if (rel.TypeID != freeRecordingStream && rel.TypeID != recordingStream) || rel.TargetType != "url" || rel.Direction != "forward" || len(rel.Attributes) != 0 || rel.Ended {
			continue
		}
		canonical := canonicalRecordingSourceURL(rel.URL.Resource)
		if canonical == "" {
			continue
		}
		// Check the whole response for legacy ambiguity, even past the list cap
		// and when the same URL was already listed as ordinary streaming.
		if rel.TypeID == freeRecordingStream {
			ambiguous = ambiguous || free != "" && free != canonical
			free = canonical
		}
		if len(canonical) <= recordingSourceMaxURL && len(result.URLs) < recordingSourceMaxLinks && !seen[canonical] {
			seen[canonical] = true
			result.URLs = append(result.URLs, canonical)
		}
	}
	if free != "" && !ambiguous {
		result.URL = &free
	}
	return result, nil
}

var recordingSourceValidators = validators.DefaultRegistry()

// Provider validators canonicalize IDs and URLs. Restrict their broader input
// shapes first: a generic video, playlist, redirect or profile cannot attest
// an audio track, even if a validator could extract an ID from it.
func canonicalRecordingSourceURL(raw string) string {
	if len(raw) > recordingSourceMaxURL {
		return ""
	}
	u, err := url.Parse(raw)
	if err != nil || u.User != nil || u.RawPath != "" || (u.Scheme != "http" && u.Scheme != "https") {
		return ""
	}
	query, err := url.ParseQuery(u.RawQuery)
	if err != nil {
		return ""
	}
	var sourceType validators.SourceType
	var mediaType string
	switch strings.ToLower(u.Host) {
	case "soundcloud.com", "www.soundcloud.com", "m.soundcloud.com":
		if !validators.IsSoundCloudTrackPermalinkPath(u.Path) || query.Has("secret_token") {
			return ""
		}
		sourceType, mediaType = validators.SourceSoundCloud, "track"
	case "music.youtube.com":
		if u.Path != "/watch" || len(query["v"]) != 1 || strings.ContainsAny(query.Get("v"), "/?") || query.Has("list") {
			return ""
		}
		sourceType, mediaType = validators.SourceYouTube, "video" // validator's name for the /watch URL shape
	default:
		return ""
	}
	validated := recordingSourceValidators.Validate(raw)
	if !validated.Valid || validated.SourceType != sourceType || validated.MediaType != mediaType {
		return ""
	}
	return validated.Canonical
}
