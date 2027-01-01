package processor

import (
	"context"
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
	if requiredMS != 0 && !catalog.CompatibleLengths(requiredMS, int(floatValue(source.Metadata(), "duration")*1000)) {
		return catalog.ErrChanged
	}
	// Identity is the provider's exact upload, not the mutable permalink,
	// title, fingerprint, user or recording that led to it.
	upload := uuid.NewSHA1(uuid.NameSpaceURL, []byte("soundq:download:v1:"+job.SourceType+":"+source.UploadID()))
	d, writer, err := p.trackRepo.ClaimDownload(ctx, upload)
	if err != nil {
		return fmt.Errorf("claim full download: %w", err)
	}
	if !writer {
		applyProviderInfo(m, source.Metadata())
		if !d.Matches(m.DurationMs) {
			return catalog.ErrChanged
		}
		if err := d.Verify(ctx, p.storage); err != nil {
			return err
		}
		m.StorageKey, m.SourceFileHash, m.FileSizeBytes = d.Key, d.SHA256, d.Size
		m.AudioQuality = AudioQuality{Codec: "mp3", BitrateKbps: d.BitrateKbps, SampleRateHz: d.Rate, Channels: 2, ContentType: "audio/mpeg"}
		m.shared = d
		return nil
	}
	claim := &downloadClaim{source: source, key: d.Key, requiredMS: requiredMS}
	defer func() {
		if m.shared.Key == "" {
			cleanup, cancel := context.WithTimeout(context.WithoutCancel(ctx), discardDownloadTimeout)
			defer cancel()
			// The lease also recovers a crashed writer or failed cleanup.
			_ = p.trackRepo.AbandonDownload(cleanup, d.Key, claim.attempted, claim.acknowledged)
		}
	}()
	_, err = p.transfer(ctx, job, m, claim)
	return err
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
	if sidecar["webpage_url"] == nil {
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
			if !d.Matches(m.DurationMs) {
				return catalog.Download{}, catalog.ErrChanged
			}
			return d, nil
		}
	}
	if c.requiredMS != 0 {
		return catalog.Download{}, catalog.ErrInvalid
	}
	return catalog.Download{}, nil
}

func sameProviderFacts(sidecar, selected map[string]any) bool {
	for _, field := range []string{"webpage_url", "extractor_key", "title", "artist", "album", "duration", "availability", "live_status"} {
		if sidecar[field] != selected[field] {
			return false
		}
	}
	return true
}
