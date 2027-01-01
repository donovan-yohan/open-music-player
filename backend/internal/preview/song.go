package preview

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"math"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/openmusicplayer/backend/internal/validators"
)

const (
	// LengthHeader asks for the whole song. Clients without it keep the excerpt,
	// and a server without full songs answers with one in the same MP3 envelope.
	LengthHeader = "X-SoundQ-Preview-Length"
	lengthFull   = "full"

	songMaxSeconds      = 600 // The Android reader's early-start limit.
	songTransferTimeout = 5 * time.Minute
	songNetworkBytes    = 48 * 1024 * 1024
	songReceiptLimit    = 32 * 1024

	// 128 kbps CBR at 48 kHz has no padding slot, so every packet is 384 bytes
	// and the encoded length follows from the duration alone.
	songPacketBytes  = 384
	songPacketFrames = 1152
	songEncoderDelay = 576 // libmp3lame's delay as Xing/LAME tags record it.
	songDecoderDelay = 529
)

// Stereo MPEG-1 Layer III, 128 kbps, 48 kHz, no CRC.
var songPacketHeader = []byte{0xff, 0xfb, 0x94, 0x64}

// Not an unavailable source: the caller serves the excerpt instead.
var errSongLength = errors.New("song length is not streamable")

// RequestTimeout bounds one preview request including authentication.
func RequestTimeout(r *http.Request) time.Duration {
	if wantsSong(r) {
		return 15*time.Second + songTransferTimeout
	}
	return 50 * time.Second
}

func wantsSong(r *http.Request) bool {
	values := r.Header.Values(LengthHeader)
	return len(values) == 1 && values[0] == lengthFull
}

// songShape is the exact gapless envelope promised before encoding finishes.
type songShape struct{ frames, packets, padding int }

func newSongShape(seconds float64) (songShape, bool) {
	if math.IsNaN(seconds) || seconds < 0.1 || seconds > songMaxSeconds {
		return songShape{}, false
	}
	frames := int(math.Round(seconds * onDemandRate))
	packets := (songEncoderDelay + songDecoderDelay + frames + songPacketFrames - 1) / songPacketFrames
	return songShape{frames, packets, packets*songPacketFrames - songEncoderDelay - frames}, true
}

func (s songShape) bytes() int { return (s.packets + 1) * songPacketBytes }

// tag is the leading Info packet: exact packet and byte counts plus trim.
func (s songShape) tag() []byte {
	tag := make([]byte, songPacketBytes)
	copy(tag, songPacketHeader)
	body := tag[36:]
	copy(body, "Info")
	binary.BigEndian.PutUint32(body[4:], 3)
	binary.BigEndian.PutUint32(body[8:], uint32(s.packets))
	binary.BigEndian.PutUint32(body[12:], uint32(s.bytes()))
	copy(body[16:], "Lavc")
	body[37] = byte(songEncoderDelay >> 4)
	body[38] = byte(songEncoderDelay&15<<4 | s.padding>>8)
	body[39] = byte(s.padding)
	return tag
}

// tolerance covers a provider duration that is slightly longer than its audio.
func (s songShape) tolerance() int {
	return max(2*onDemandRate, s.frames/100)/songPacketFrames + 1
}

// CaptureSong returns a complete MP3 for a canonical Discover key. The caller
// must authorize capture before calling. Never fall back to a clip or use
// songWriter.finish, which can pad a short stream with silence.
func (c *Catalog) CaptureSong(ctx context.Context, key string) ([]byte, error) {
	if c == nil || c.song == nil || CanonicalSourceType(key) == validators.SourceUnknown {
		return nil, errPreviewSource
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	select {
	case c.active <- struct{}{}:
		defer func() { <-c.active }()
	default:
		return nil, errPreviewAcquisition
	}
	ctx, cancel := context.WithTimeout(ctx, acquisitionTimeout+songTransferTimeout)
	defer cancel()
	startup := time.AfterFunc(acquisitionTimeout, cancel)
	defer startup.Stop()
	out := songWriter{ctx: ctx, startup: startup}
	err := c.song(ctx, key, &out)
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if err != nil {
		return nil, err
	}
	if out.err != nil || !out.committed || len(out.carry) != 0 || out.sent != out.shape.packets ||
		FullSongFrames(out.capture, onDemandRate) != out.shape.frames {
		return nil, errPreviewAcquisition
	}
	return out.capture, nil
}

// serveSong writes a length-exact MP3 while it is still being encoded. A failed
// or short encode closes the response below its declared length, which no client
// can mistake for the end of the song. It returns errSongLength before writing
// anything when the caller should serve an excerpt instead.
func (c *Catalog) serveSong(ctx context.Context, w http.ResponseWriter, key string) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	startup := time.AfterFunc(acquisitionTimeout, cancel)
	defer startup.Stop()
	out := songWriter{ctx: ctx, w: w, startup: startup}
	err := c.song(ctx, key, &out)
	if out.err != nil {
		err = out.err
	}
	if err != nil || !out.committed {
		if out.committed {
			return nil
		}
		if err == nil {
			err = errPreviewAcquisition
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return err
	}
	out.finish()
	return nil
}

// songWriter checks and forwards whole CBR packets. The status is committed only
// when the first real packet exists.
type songWriter struct {
	ctx       context.Context
	w         http.ResponseWriter
	capture   []byte // When w is nil, keep the exact envelope in memory.
	startup   *time.Timer
	shape     songShape
	carry     []byte
	sent      int
	committed bool
	err       error
}

// begin starts an attempt. A refused one can leave part of a packet behind.
func (s *songWriter) begin(shape songShape) { s.shape, s.carry = shape, s.carry[:0] }

func (s *songWriter) Write(data []byte) (int, error) {
	if s.err != nil {
		return 0, s.err
	}
	if s.w == nil && len(data) > (s.shape.packets-s.sent)*songPacketBytes-len(s.carry) {
		s.err = errPreviewAcquisition
		return 0, s.err
	}
	s.carry = append(s.carry, data...)
	whole := len(s.carry) / songPacketBytes * songPacketBytes
	if whole == 0 {
		return len(data), nil
	}
	for at := 0; at < whole; at += songPacketBytes {
		head := s.carry[at : at+4]
		if head[0] != songPacketHeader[0] || head[1] != songPacketHeader[1] || head[2] != songPacketHeader[2] || head[3]>>6 == 3 {
			s.err = errPreviewAcquisition
			return 0, s.err
		}
	}
	// The encoder stops at the promised duration; its flush packet can overhang.
	packets := s.carry[:min(whole, (s.shape.packets-s.sent)*songPacketBytes)]
	if len(packets) != 0 {
		if s.err = s.commit(); s.err == nil {
			s.err = s.forward(packets)
		}
		if s.err != nil {
			return 0, s.err
		}
	}
	s.carry = append(s.carry[:0], s.carry[whole:]...)
	return len(data), nil
}

func (s *songWriter) commit() error {
	if s.committed {
		return nil
	}
	if s.shape.packets == 0 || !s.startup.Stop() || s.ctx.Err() != nil {
		return context.DeadlineExceeded
	}
	if s.w == nil {
		s.capture = make([]byte, 0, s.shape.bytes())
		s.capture = append(s.capture, s.shape.tag()...)
		s.committed = true
		return nil
	}
	_ = http.NewResponseController(s.w).SetWriteDeadline(time.Now().Add(songTransferTimeout))
	h := s.w.Header()
	h.Set("Content-Type", "audio/mpeg")
	h.Set("Content-Length", strconv.Itoa(s.shape.bytes()))
	h.Set("X-SoundQ-Preview-Sample-Rate", strconv.Itoa(onDemandRate))
	h.Set("X-SoundQ-Preview-Frames", strconv.Itoa(s.shape.frames))
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("X-Accel-Buffering", "no")
	s.w.WriteHeader(http.StatusOK)
	s.committed = true
	_, err := s.w.Write(s.shape.tag())
	return err
}

func (s *songWriter) forward(packets []byte) error {
	if err := s.ctx.Err(); err != nil {
		return err
	}
	if s.w == nil {
		s.capture = append(s.capture, packets...)
		s.sent += len(packets) / songPacketBytes
		return nil
	}
	if _, err := s.w.Write(packets); err != nil {
		return err
	}
	s.sent += len(packets) / songPacketBytes
	return http.NewResponseController(s.w).Flush()
}

// finish fills a small shortfall with silence. Anything larger is a truncated
// source and stays short of the declared length.
func (s *songWriter) finish() {
	missing := s.shape.packets - s.sent
	if len(s.carry) != 0 || missing > s.shape.tolerance() {
		return
	}
	silence := make([]byte, songPacketBytes)
	copy(silence, songPacketHeader)
	_ = s.forward(bytes.Repeat(silence, missing))
}

type songTarget struct {
	Duration     float64 `json:"duration"`
	Media        string  `json:"url"`
	Protocol     string  `json:"protocol"`
	License      string  `json:"license"`
	Availability string  `json:"availability"`
}

// Only a declaration on the exact public upload counts. Search text, artist
// names and even an exact recording link are not reuse permission.
func (t songTarget) publicDomain() bool {
	if t.Availability != "public" {
		return false
	}
	switch strings.ToLower(strings.TrimSpace(t.License)) {
	case "public domain", "cc-zero", "cc0", "cc0 1.0", "https://creativecommons.org/publicdomain/zero/1.0/":
		return true
	}
	return false
}

func (s ytdlpSelection) songTarget(data []byte, source validators.SourceType) (songTarget, error) {
	var t songTarget
	if json.Unmarshal(data, &t) != nil || !s.matches(data) || len(t.Media) > 24*1024 {
		return t, errPreviewAcquisition
	}
	u, err := url.Parse(t.Media)
	if err != nil || u.Scheme != "https" || u.User != nil || u.Fragment != "" || u.Opaque != "" || u.Host != u.Hostname() || !previewOrigin(source, u.Hostname()) {
		return t, errPreviewAcquisition
	}
	// Extractor endpoints are not media origins.
	within := func(domain string) bool { return u.Host == domain || strings.HasSuffix(u.Host, "."+domain) }
	if source == validators.SourceYouTube && !within("googlevideo.com") ||
		source == validators.SourceSoundCloud && !within("sndcdn.com") && !within("media-streaming.soundcloud.cloud") {
		return t, errPreviewAcquisition
	}
	switch t.Protocol {
	case "https", "http", "m3u8", "m3u8_native":
	default:
		return t, errPreviewAcquisition
	}
	// YouTube's page duration is whole seconds; its media URL carries the exact one.
	if exact, err := strconv.ParseFloat(u.Query().Get("dur"), 64); err == nil && source == validators.SourceYouTube && math.Abs(exact-t.Duration) <= 2 {
		t.Duration = exact
	}
	return t, nil
}

func (p ytdlpPreview) streamSong(ctx context.Context, key string, out *songWriter) error {
	u := parseSource(key)
	source := canonicalSource(u)
	if source != validators.SourceYouTube && source != validators.SourceSoundCloud {
		return errPreviewSource
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	dir, err := os.MkdirTemp("", "soundq-preview-*")
	if err != nil {
		return errPreviewAcquisition
	}
	defer os.RemoveAll(dir)
	egress, proxy, closeEgress, err := p.startEgress(ctx, cancel, source, songNetworkBytes)
	if err != nil {
		return err
	}
	defer closeEgress()
	return withFreshLinks(ctx, dir, func(dir string) (bool, error) {
		return p.encodeSong(ctx, cancel, dir, u, source, key, egress, proxy, out)
	})
}

// encodeSong reports whether the provider refused the link before any audio.
func (p ytdlpPreview) encodeSong(ctx context.Context, cancel context.CancelFunc, dir string, u *url.URL, source validators.SourceType, key string, egress *previewEgress, proxy string, out *songWriter) (bool, error) {
	selection := previewSelection(u, source)
	args := p.selectionArgs(selection, source, proxy, "abr~128")
	fields := "extractor_key,id,webpage_url,duration,url,protocol"
	if out.w == nil {
		args = append(args, "--no-check-formats")
		if source == validators.SourceSoundCloud {
			// selectionArgs disables all default plugin directories. Only this
			// packaged extractor carries through public SoundCloud visibility.
			args = append(args, "--plugin-dirs", "/usr/share/soundq/radio-plugins")
		}
		fields += ",license,availability"
	}
	args = append(args, "--simulate", "--print", "%(.{"+fields+"})j", "--", key)
	receipt := songReceipt{cancel: cancel}
	if !p.runSupervised(ctx, dir, ".song-probed", p.executable, args, &receipt, nil, "") || egress.refused.Load() {
		return false, errPreviewAcquisition
	}
	target, err := selection.songTarget(receipt.buf.Bytes(), source)
	if err != nil {
		return false, err
	}
	if out.w == nil && !target.publicDomain() {
		return false, errPreviewSource
	}
	shape, ok := newSongShape(target.Duration)
	if !ok {
		return false, errSongLength
	}
	out.begin(shape)
	// Nested HTTPS requests (HLS) still use the same guarded CONNECT.
	ff := []string{"-nostdin", "-loglevel", "warning", "-xerror", "-protocol_whitelist", "https,tls,tcp,crypto,httpproxy", "-tls_verify", "1", "-rw_timeout", "4000000", "-probesize", "131072", "-analyzeduration", "1000000", "-threads", "1", "-format_whitelist", "mov,matroska,mp3,aac,ogg,flac,hls,mpegts"}
	if strings.HasPrefix(target.Protocol, "m3u8") {
		// One connection per segment. A host may drop an idle connection, which FFmpeg
		// recovers from but logs exactly like a segment that was cut short.
		ff = append(ff, "-f", "hls", "-http_persistent", "0")
	}
	ff = append(ff, "-i", target.Media, "-t", strconv.FormatFloat(target.Duration, 'f', 6, 64),
		"-map", "0:a:0", "-vn", "-sn", "-dn", "-map_metadata", "-1", "-map_chapters", "-1", "-threads", "1", "-filter_threads", "1",
		"-ar", strconv.Itoa(onDemandRate), "-ac", "2", "-c:a", "libmp3lame", "-b:a", "128k",
		"-write_xing", "0", "-id3v2_version", "0", "-write_id3v1", "0", "-flush_packets", "1", "-f", "mp3", "pipe:1")
	log := mediaLog{gap: cancel}
	if !p.runSupervised(ctx, dir, ".song-complete", p.ffmpeg, ff, out, &log, proxy) || egress.refused.Load() {
		return log.refused && !out.committed, errPreviewAcquisition
	}
	return false, nil
}

// linkAttempts covers provider links that are dead on arrival. YouTube refuses
// whole-file requests on about a third of its links; a new link for the same
// video is independent of the last one.
const linkAttempts = 3

// withFreshLinks repeats one acquisition of the same source while the provider
// refuses its link. The caller's deadline still bounds all attempts together.
func withFreshLinks(ctx context.Context, dir string, acquire func(dir string) (refused bool, err error)) error {
	for attempt := 1; ; attempt++ {
		work := filepath.Join(dir, strconv.Itoa(attempt))
		if os.Mkdir(work, 0700) != nil {
			return errPreviewAcquisition
		}
		refused, err := acquire(work)
		if err == nil || !refused || attempt == linkAttempts || ctx.Err() != nil {
			return err
		}
	}
}

type songReceipt struct {
	buf    bytes.Buffer // Do not promote ReadFrom: os/exec copies to Write.
	cancel context.CancelFunc
}

func (s *songReceipt) Write(data []byte) (int, error) {
	if len(data) > songReceiptLimit-s.buf.Len() {
		s.cancel()
		return 0, errPreviewAcquisition
	}
	return s.buf.Write(data)
}

// mediaLog reads FFmpeg's log for the two facts its exit status hides. A refused
// link can be replaced. A gap stops a song: FFmpeg skips an HLS segment it cannot
// open and still exits successfully.
type mediaLog struct {
	tail    []byte
	gap     context.CancelFunc // Nil for excerpts, which may be shorter than asked.
	refused bool
}

var songGapMessages = [][]byte{[]byte("failed too many times, skipping"), []byte("Stream ends prematurely")}

func (l *mediaLog) Write(data []byte) (int, error) {
	l.tail = append(l.tail, data...)
	if bytes.Contains(l.tail, []byte("HTTP error 403 Forbidden")) {
		l.refused = true
	}
	for _, message := range songGapMessages {
		if l.gap != nil && bytes.Contains(l.tail, message) {
			l.gap()
		}
	}
	// A message can arrive in two writes.
	l.tail = append(l.tail[:0], l.tail[max(0, len(l.tail)-64):]...)
	return len(data), nil
}

// runSupervised keeps a shell as the process-group leader until the group has
// been signaled, so a numeric group ID is never signaled after its leader is
// reaped. The program and its arguments are positional, not shell source.
func (p ytdlpPreview) runSupervised(ctx context.Context, dir, receipt, executable string, args []string, stdout, stderr io.Writer, proxy string) bool {
	if ctx.Err() != nil {
		return false
	}
	const supervise = `trap 'kill -KILL 0' TERM EXIT
umask 077
receipt="$1"; shift
"$@" &
wait "$!" && : > "$receipt"`
	cmd := exec.CommandContext(ctx, "/bin/sh", append([]string{"-c", supervise, "soundq-preview", receipt, executable}, args...)...)
	cmd.Dir = dir
	cmd.Env = p.environment(dir)
	if proxy != "" {
		cmd.Env = append(cmd.Env, "http_proxy="+proxy, "https_proxy="+proxy)
	}
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	// The supervisor waits asynchronously so TERM interrupts its wait and
	// enters the same group teardown as an ordinary exit.
	cmd.Cancel = func() error { return cmd.Process.Signal(syscall.SIGTERM) }
	cmd.WaitDelay = 250 * time.Millisecond
	if proxy != "" {
		// A slow listener still owns the encoder's last pipe buffer after it
		// exits. The response write deadline bounds that wait.
		cmd.WaitDelay = songTransferTimeout
	}
	cmd.Stdout = stdout
	cmd.Stderr = stderr // Nil is the null device. Never surface diagnostics.
	runErr := cmd.Run()
	return ctx.Err() == nil && completedPreview(runErr, filepath.Join(dir, receipt))
}
