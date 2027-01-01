package processor

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"os"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/download"
	"github.com/openmusicplayer/backend/internal/preview"
)

// AcquireRadio stops at the same full download as Process. Only Process can
// create a listener's track, attach a playlist or record a completed import.
// The pool must still authorize this file for the particular recording.
func (p *Processor) AcquireRadio(ctx context.Context, key string, durationMS int) (catalog.Download, error) {
	provider := string(preview.CanonicalSourceType(key))
	if durationMS <= 0 || key == "" || preview.SourceKey(provider, key) != key {
		return catalog.Download{}, catalog.ErrInvalid
	}
	m, err := p.acquire(ctx, &download.DownloadJob{URL: key, SourceType: provider}, durationMS)
	if err != nil {
		return catalog.Download{}, err
	}
	if !m.shared.Matches(durationMS) {
		return catalog.Download{}, catalog.ErrChanged
	}
	return m.shared, nil
}

// A guarded source is an input to the existing transfer, not a second
// downloader. Only explicit imports may use the ordinary unshared path, and
// only before selecting a shared source. Never retry a transfer as private.
func (p *Processor) acquire(ctx context.Context, job *download.DownloadJob, requiredMS int) (*TrackMetadata, error) {
	if p.storage == nil {
		return nil, fmt.Errorf("object storage is not configured")
	}
	m := downloadMetadata(job)
	key := preview.SourceKey(job.SourceType, job.URL)
	if key != "" && p.trackRepo != nil {
		enabled, err := p.trackRepo.SharedDownloadsEnabled(ctx, job.SourceType)
		if err != nil {
			return nil, fmt.Errorf("check shared download: %w", err)
		}
		if enabled {
			selected := false
			err := preview.WithDownloadSource(ctx, key, func(source *preview.DownloadSource) error {
				selected = true
				return p.acquireSelected(ctx, job, m, source, requiredMS)
			})
			if err == nil {
				return m, nil
			}
			if requiredMS != 0 || selected || ctx.Err() != nil {
				return nil, err
			}
		}
	}
	if requiredMS != 0 {
		return nil, catalog.ErrUnavailable
	}
	return p.transfer(ctx, job, m, nil)
}

type downloadClaim struct {
	source       *preview.DownloadSource
	key          string
	requiredMS   int
	attempted    bool
	acknowledged bool
}

func (p *Processor) acquireSelected(ctx context.Context, job *download.DownloadJob, m *TrackMetadata, source *preview.DownloadSource, requiredMS int) error {
	advertisedMS := int(floatValue(source.Metadata(), "duration") * 1000)
	if requiredMS != 0 && !catalog.CompatibleLengths(requiredMS, advertisedMS, source.RoundedDuration()) {
		return catalog.ErrChanged
	}
	// Identity is the provider's exact upload, not the mutable permalink,
	// title, fingerprint, user or recording that led to it.
	upload := providerUpload(job.SourceType, source.UploadID())
	d, writer, err := p.trackRepo.ClaimDownload(ctx, upload)
	if err != nil {
		return fmt.Errorf("claim full download: %w", err)
	}
	if !writer {
		applyProviderInfo(m, source.Metadata())
		if err := checkDownloadDuration(d, m, source, requiredMS); err != nil {
			return err
		}
		if err := d.Verify(ctx, p.storage); err != nil {
			return err
		}
		m.StorageKey, m.SourceFileHash, m.FileSizeBytes = d.Key, d.SHA256, d.Size
		m.AudioQuality = AudioQuality{Codec: "mp3", BitrateKbps: d.BitrateKbps, SampleRateHz: d.Rate, Channels: 2, ContentType: "audio/mpeg"}
		// Never accept a probe as the transfer. The receipt commits to the
		// pinned sidecar, this exact selection and the just-verified object.
		m.publicLyricProof = nil
		if d.LyricProofHash != "" && d.LyricStreamMS > 0 && d.LyricProofHash == lyricTransferHash(d, m.Raw) {
			m.publicLyricProof = checkedYouTubeFacts(m.SourceURL, m.SourceType, m.Raw)
			m.AudioQuality.streamDurationMS = d.LyricStreamMS
		}
		m.importUpload = upload
		m.shared = d
		return nil
	}
	claim := &downloadClaim{source: source, key: d.Key, requiredMS: requiredMS}
	defer func() {
		if m.shared.Key == "" {
			p.abandonDownload(ctx, d.Key, claim.attempted, claim.acknowledged)
		}
	}()
	_, err = p.transfer(ctx, job, m, claim)
	return err
}

func providerUpload(provider, id string) uuid.UUID {
	return uuid.NewSHA1(uuid.NameSpaceURL, []byte("soundq:download:v1:"+provider+":"+id))
}

// Every explicit network import needs a rendition identity, even when the
// recording was ineligible for Radio before selection. With no provider ID,
// reuse only the exact input and digest. Neither grants shared playback.
func (m *TrackMetadata) importIdentity() uuid.UUID {
	if id := stringValue(m.Raw, "id"); id != "" {
		return providerUpload(m.SourceType, id)
	}
	return uuid.NewSHA1(uuid.NameSpaceURL, []byte("soundq:import-url:v1:"+m.SourceType+":"+m.SourceURL))
}

func (p *Processor) abandonDownload(ctx context.Context, key string, attempted, acknowledged bool) {
	cleanup, cancel := context.WithTimeout(context.WithoutCancel(ctx), discardDownloadTimeout)
	defer cancel()
	// Never erase a committed receipt if the caller lost the transaction ACK.
	_ = p.trackRepo.AbandonDownload(cleanup, key, attempted, acknowledged)
}

// Inspect the exact spool without moving the upload cursor. An unsupported
// rendition may still be imported privately; it never becomes a Radio grant.
func (c *downloadClaim) inspect(file *os.File, m *TrackMetadata, quality AudioQuality, digest string, size int64) (catalog.Download, error) {
	if stringValue(m.Raw, "id") != c.source.UploadID() {
		return catalog.Download{}, catalog.ErrChanged
	}
	// The downloader deliberately never receives a page it could re-extract.
	// Restore only that checked field for lyric evidence, and only when the
	// actual transfer receipt agrees with the selection. A cache hit has no
	// new transfer receipt. Do not retain signed media URLs from the sidecar.
	sidecar := m.Raw
	applyProviderInfo(m, c.source.Metadata())
	m.publicLyricProof = nil
	if _, present := sidecar["webpage_url"]; !present {
		sidecar["webpage_url"] = m.Raw["webpage_url"]
	}
	if sameProviderFacts(sidecar, m.Raw) {
		m.publicLyricProof = capturePublicLyricProof(m.SourceURL, m.SourceType, sidecar)
	}
	if quality.Codec == "mp3" && quality.Channels == 2 && quality.BitrateKbps > 0 && size <= catalog.MaxSongBytes {
		data := make([]byte, size)
		if _, err := io.ReadFull(io.NewSectionReader(file, 0, size), data); err != nil {
			return catalog.Download{}, err
		}
		rate, frames, err := catalog.InspectDownload(data, digest)
		if err == nil && rate == quality.SampleRateHz {
			d := catalog.Download{Key: c.key, SHA256: digest, Size: size, Rate: rate, Frames: frames, BitrateKbps: quality.BitrateKbps}
			if err := checkDownloadDuration(d, m, c.source, c.requiredMS); err != nil {
				return catalog.Download{}, err
			}
			if m.publicLyricProof != nil && quality.streamDurationMS > 0 {
				d.LyricStreamMS = quality.streamDurationMS
				d.LyricProofHash = lyricTransferHash(d, m.Raw)
				if d.LyricProofHash == "" {
					d.LyricStreamMS = 0
				}
			}
			return d, nil
		}
	}
	if c.requiredMS != 0 {
		return catalog.Download{}, catalog.ErrInvalid
	}
	return catalog.Download{}, nil
}

// A whole-second YouTube listing without a media duration may be rounded
// up. Allow only that last partial second, never a different Radio recording.
// Check the same measured frames for a new transfer and a cached object.
func checkDownloadDuration(d catalog.Download, m *TrackMetadata, source *preview.DownloadSource, requiredMS int) error {
	if requiredMS != 0 && !d.Matches(requiredMS) {
		return catalog.ErrChanged
	}
	if d.Matches(m.DurationMs) {
		return nil
	}
	delta := int64(m.DurationMs)*int64(d.Rate) - int64(d.Frames)*1000
	if !source.RoundedDuration() || d.Rate <= 0 || d.Frames <= 0 || delta <= 0 || delta >= 1000*int64(d.Rate) {
		return catalog.ErrChanged
	}
	m.DurationMs = int(int64(d.Frames) * 1000 / int64(d.Rate))
	return nil
}

// Store only a digest and ffprobe duration. The selection is the sanitized
// scalar projection (including the upload ID and format, never the media URL).
// A new extractor pin invalidates old evidence without invalidating audio.
func lyricTransferHash(d catalog.Download, selection map[string]any) string {
	data, err := json.Marshal([]any{"soundq:youtube-lyrics:v1", playAlongYTDLPVersion,
		d.Key, d.SHA256, d.Size, d.LyricStreamMS, selection})
	if err != nil {
		return ""
	}
	return fmt.Sprintf("%x", sha256.Sum256(data))
}

func sameProviderFacts(sidecar, selected map[string]any) bool {
	// A postprocessed sidecar may omit the input format, not contradict it.
	if format, present := sidecar["format_id"]; present && format != selected["format_id"] {
		return false
	}
	for _, field := range []string{"webpage_url", "extractor_key", "title", "artist", "album", "duration", "availability", "live_status"} {
		if sidecar[field] != selected[field] {
			return false
		}
	}
	return true
}
