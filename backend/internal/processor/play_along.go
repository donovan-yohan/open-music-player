package processor

import (
	"net/url"
	"strings"

	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/matcher"
	"github.com/openmusicplayer/backend/internal/validators"
)

// Keep in sync with the durable server image only after requalifying the
// pinned extractors' visibility and sanitized info-JSON contract. A version
// mismatch never blocks ingestion; it only withholds lyric egress authority.
const playAlongYTDLPVersion = "2026.10.26"

type providerLyricProof struct {
	url    string
	native db.SourceNativeLyrics
}

// yt-dlp's pinned YouTube video extractor emits availability from its public
// badge or determinate privacy/unlisted/auth signals. An absent, unknown, or
// non-public value is never authority. The pinned SoundCloud extractor doesn't
// project API sharing into the info JSON, so SoundCloud is deliberately closed.
// Read only the downloaded item's sidecar, not job metadata or playlist entries.
func capturePublicLyricProof(sourceURL, sourceType string, raw map[string]any) *providerLyricProof {
	version, _ := raw["_version"].(map[string]any)
	if stringValue(version, "version") != playAlongYTDLPVersion {
		return nil
	}
	return checkedYouTubeFacts(sourceURL, sourceType, raw)
}

// Call only after validating the transfer's extractor version, directly or
// through a matching pinned transfer receipt. Selection alone is not proof.
func checkedYouTubeFacts(sourceURL, sourceType string, raw map[string]any) *providerLyricProof {
	if sourceType != "youtube" || stringValue(raw, "extractor_key") != "Youtube" ||
		stringValue(raw, "availability") != "public" || stringValue(raw, "live_status") != "not_live" {
		return nil
	}
	validator := validators.NewYouTubeValidator()
	selected := validator.Validate(sourceURL)
	extracted := validator.Validate(stringValue(raw, "webpage_url"))
	if !safeYouTubeLyricURL(sourceURL) || !selected.Valid || (selected.MediaType != "video" && selected.MediaType != "short") ||
		!extracted.Valid || selected.MediaID != stringValue(raw, "id") || selected.Canonical != extracted.Canonical ||
		stringValue(raw, "webpage_url") != extracted.Canonical {
		return nil
	}
	title, artist := stringValue(raw, "title"), stringValue(raw, "artist")
	seconds, _ := raw["duration"].(float64)
	if strings.TrimSpace(title) == "" || strings.TrimSpace(artist) == "" || !(seconds >= 1 && seconds <= 3600) {
		return nil
	}
	return &providerLyricProof{url: sourceURL, native: db.SourceNativeLyrics{
		Title: title, Artist: artist, Album: stringValue(raw, "album"),
		Version: matcher.ParseTitle(title).Version, DurationMS: int(seconds*1000 + 0.5),
	}}
}

func safeYouTubeLyricURL(raw string) bool {
	u, err := url.Parse(raw)
	if err != nil || u.User != nil || u.Opaque != "" || u.Host == "" || u.Host != u.Hostname() {
		return false
	}
	q, err := url.ParseQuery(u.RawQuery)
	return err == nil && len(q["v"]) <= 1
}

func (m *TrackMetadata) committedLyricEvidence() (db.SourceNativeLyrics, bool) {
	proof := m.publicLyricProof
	playable := m.AudioQuality.streamDurationMS
	if proof == nil || proof.url != m.SourceURL || m.SourceType != "youtube" || m.StorageKey == "" || m.SourceFileHash == "" || m.FileSizeBytes <= 0 || playable == 0 {
		return db.SourceNativeLyrics{}, false
	}
	// Refuse a mismatch even though the probe measures the committed object.
	// These estimates corroborate identity, not acoustic alignment.
	if delta := playable - proof.native.DurationMS; delta < -1000 || delta > 1000 {
		return db.SourceNativeLyrics{}, false
	}
	native := proof.native
	native.DurationMS = playable
	return native, true
}
