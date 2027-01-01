package preview

import (
	"context"
	"encoding/json"
	"maps"
	"os"
	"path/filepath"
	"strings"

	"github.com/openmusicplayer/backend/internal/validators"
)

// DownloadSource lends the ordinary importer a single, checked provider input.
// It never reads from a preview response. The ephemeral URL stays inside the
// guarded provider session, not in a queue, database, log or retry receipt.
type DownloadSource struct {
	adapter ytdlpPreview
	egress  *previewEgress
	proxy   string
	info    map[string]any
	rounded bool
}

func (s *DownloadSource) UploadID() string { return s.info["id"].(string) }

func (s *DownloadSource) RoundedDuration() bool { return s.rounded }

// Metadata returns only provider facts, never a previous listener's job fields.
func (s *DownloadSource) Metadata() map[string]any {
	raw := make(map[string]any)
	for k, v := range s.info {
		if k != "url" {
			raw[k] = v
		}
	}
	return raw
}

// WithDownloadSource shares Discover's exact-source validation, public-IP
// proxy and process supervision, but not its excerpt or progressive encoder.
func WithDownloadSource(ctx context.Context, key string, use func(*DownloadSource) error) error {
	p, err := newYTDLPPreview()
	if err != nil {
		return errPreviewAcquisition
	}
	return p.withDownloadSource(ctx, key, use)
}

func (p ytdlpPreview) withDownloadSource(ctx context.Context, key string, use func(*DownloadSource) error) error {
	u := parseSource(key)
	source := canonicalSource(u)
	if source != validators.SourceYouTube && source != validators.SourceSoundCloud {
		return errPreviewSource
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	dir, err := os.MkdirTemp("", "soundq-source-*")
	if err != nil {
		return errPreviewAcquisition
	}
	defer os.RemoveAll(dir)
	egress, proxy, closeEgress, err := p.startEgress(ctx, cancel, source, songNetworkBytes)
	if err != nil {
		return err
	}
	defer closeEgress()
	selection := previewSelection(u, source)
	// Omit the preview bitrate preference. Select the best permitted audio,
	// with the existing bounded muxed fallback, before freezing that rendition.
	args := p.selectionArgs(selection, source, proxy, "")
	if source == validators.SourceSoundCloud {
		args = append(args, "--plugin-dirs", "/usr/share/soundq/radio-plugins")
	}
	const fields = "extractor_key,id,webpage_url,duration,url,protocol,license,availability,live_status,title,fulltitle,artist,album,uploader,channel,format_id,ext,acodec,vcodec,abr,asr,audio_channels"
	args = append(args, "--no-check-formats", "--simulate", "--print", "%(.{"+fields+"})j", "--", key)
	probe, stop := context.WithTimeout(ctx, acquisitionTimeout)
	receipt := songReceipt{cancel: stop}
	ok := p.runSupervised(probe, dir, ".source-probed", p.executable, args, &receipt, nil, "")
	stop()
	if !ok || egress.refused.Load() {
		return errPreviewAcquisition
	}
	data := receipt.buf.Bytes()
	target, err := selection.songTarget(data, source)
	if err != nil || !target.publicDomain() {
		return errPreviewSource
	}
	if _, ok := newSongShape(target.Duration); !ok {
		return errSongLength
	}
	var info map[string]any
	if json.Unmarshal(data, &info) != nil {
		return errPreviewAcquisition
	}
	// Only these scalar fields may reach --load-info-json. In particular
	// never accept a second URL, a format list, HTTP headers or file paths.
	allowed := make(map[string]any)
	for field := range strings.SplitSeq(fields, ",") {
		switch v := info[field].(type) {
		case string, float64:
			allowed[field] = v
		}
	}
	// Keep the selected media duration through transfer and cache hits. The
	// original page can be rounded by nearly a second on short uploads.
	allowed["duration"] = target.Duration
	if id, _ := allowed["id"].(string); id == "" || len(id) > 256 {
		return errPreviewSource
	}
	switch allowed["ext"] {
	case "m4a", "webm", "mp4", "mp3", "opus", "ogg", "aac", "flac", "wav":
	default:
		return errPreviewSource
	}
	return use(&DownloadSource{p, egress, proxy, allowed, target.rounded})
}

// Run applies only transport restrictions to the processor's full-quality
// command. No second extraction can switch uploads after the permission check.
func (s *DownloadSource) Run(ctx context.Context, dir string, args []string) error {
	input := filepath.Join(dir, "selected.json")
	// yt-dlp will otherwise re-extract webpage_url when the chosen media
	// fails. A failed transfer must not switch to a new, unchecked upload.
	info := maps.Clone(s.info)
	delete(info, "webpage_url")
	data, err := json.Marshal(info)
	if err != nil || os.WriteFile(input, data, 0600) != nil {
		return errPreviewAcquisition
	}
	args = append(args, "--ignore-config", "--no-plugin-dirs", "--no-remote-components", "--no-js-runtimes",
		"--no-cache-dir", "--no-cookies", "--no-cookies-from-browser", "--proxy", s.proxy,
		"--socket-timeout", "4", "--retries", "0", "--fragment-retries", "0", "--abort-on-unavailable-fragments",
		"--no-check-formats", "--downloader", "m3u8:native", "--load-info-json", input)
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	stop := context.AfterFunc(s.egress.ctx, cancel)
	defer stop()
	if !s.adapter.runSupervised(ctx, dir, ".download-complete", s.adapter.executable, args, nil, nil, "") || s.egress.refused.Load() {
		return errPreviewAcquisition
	}
	return nil
}
