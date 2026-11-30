package api

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"io"
	"strings"
	"time"

	"github.com/openmusicplayer/backend/internal/storage"
)

const (
	playbackDurationMaxBytes = 16 << 20
	playbackDurationTimeout  = time.Second
	playbackDurationWorkers  = 2
)

type playbackDurationStorage interface {
	OpenPlaybackSource(context.Context, string, int64) (io.ReadCloser, int64, error)
}

// Only immutable download WAVs have a qualified extent in this slice. Read
// from the same internal key as the signed GET, never from the bearer URL.
// The create-only namespace prevents reuse after this read; the complete
// digest prevents a stale row or like-sized body from qualifying now. A
// failed optional proof does not block issuance of the ordinary signed URL.
func (h *PlaybackHandlers) storedWAVSourceDuration(ctx context.Context, key, digest string, size int64) int64 {
	objects, ok := h.storage.(playbackDurationStorage)
	if !ok || ctx.Err() != nil || size < 44 || size > playbackDurationMaxBytes || !strings.HasSuffix(key, ".wav") || !storage.IsDownloadSourceKey(key) {
		return 0
	}
	select {
	case h.durationWorkers <- struct{}{}:
		defer func() { <-h.durationWorkers }()
	default:
		return 0
	}
	ctx, cancel := context.WithTimeout(ctx, playbackDurationTimeout)
	defer cancel()
	body, getSize, err := objects.OpenPlaybackSource(ctx, key, size)
	if body == nil {
		return 0
	}
	var ms int64
	if err == nil && getSize == size && ctx.Err() == nil {
		ms = proveWAVDuration(body, digest, size)
	}
	if ms == 0 {
		cancel() // Abort a rejected or incomplete response before closing it.
	}
	// Close is synchronous and remains inside the permit. A failed Close or
	// a deadline/cancellation during cleanup cannot publish a duration.
	if err := body.Close(); err != nil || ctx.Err() != nil {
		return 0
	}
	return ms
}

func proveWAVDuration(body io.Reader, digest string, size int64) int64 {
	hash := sha256.New()
	read := playbackProofReader{body: body}
	input := io.TeeReader(io.LimitReader(&read, size), hash)
	ms := pcmWAVDurationMS(input, size)
	if ms == 0 || read.bytes != size {
		return 0
	}
	// Ask the response body, not the limited parser reader, for its terminal
	// result. The parser's byte budget cannot stand in for a completed GET.
	var extra [1]byte
	if n, err := read.Read(extra[:]); n != 0 || err != io.EOF {
		return 0
	}
	if digest != "sha256:"+hex.EncodeToString(hash.Sum(nil)) {
		return 0
	}
	return ms
}

// Preserve an error reported alongside the last bytes: ReadFull and CopyN
// can return success once they have enough bytes even if that read errored.
type playbackProofReader struct {
	body     io.Reader
	bytes    int64
	terminal error
}

func (r *playbackProofReader) Read(p []byte) (int, error) {
	if r.terminal != nil {
		return 0, r.terminal
	}
	n, err := r.body.Read(p)
	if n == 0 && err == nil && len(p) > 0 {
		err = io.ErrNoProgress
	}
	r.bytes += int64(n)
	r.terminal = err
	return n, err
}

// Exact extent for 16-bit mono/stereo RIFF PCM only: every complete data
// block is one decodable source frame, with no priming, compression or edit
// list. Match the native file decoder's RIFF/block/rate rules for this subset
// and consume even ignored chunks for the byte binding. No decoded PCM or
// whole object is retained, and metadata cannot choose a codec/extent.
func pcmWAVDurationMS(input io.Reader, size int64) int64 {
	var header [16]byte
	if _, err := io.ReadFull(input, header[:12]); err != nil || string(header[:4]) != "RIFF" ||
		string(header[8:12]) != "WAVE" || int64(binary.LittleEndian.Uint32(header[4:8]))+8 != size {
		return 0
	}
	var rate, block, dataSize int64
	for left, chunks := size-12, 0; left > 0; chunks++ {
		if chunks == 256 || left < 8 {
			return 0
		}
		if _, err := io.ReadFull(input, header[:8]); err != nil {
			return 0
		}
		n := int64(binary.LittleEndian.Uint32(header[4:8]))
		padded := n + n%2
		if padded > left-8 {
			return 0
		}
		left -= 8 + padded
		switch string(header[:4]) {
		case "fmt ":
			if rate != 0 || n != 16 {
				return 0
			}
			if _, err := io.ReadFull(input, header[:]); err != nil {
				return 0
			}
			encoding, channels := binary.LittleEndian.Uint16(header[:2]), binary.LittleEndian.Uint16(header[2:4])
			rate = int64(binary.LittleEndian.Uint32(header[4:8]))
			byteRate := int64(binary.LittleEndian.Uint32(header[8:12]))
			block = int64(binary.LittleEndian.Uint16(header[12:14]))
			if encoding != 1 || (channels != 1 && channels != 2) || binary.LittleEndian.Uint16(header[14:16]) != 16 ||
				rate < 8000 || rate > 192000 || block != int64(channels)*2 || rate*block != byteRate {
				return 0
			}
			continue
		case "data":
			if dataSize != 0 || n == 0 {
				return 0
			}
			dataSize = n
		}
		if _, err := io.CopyN(io.Discard, input, padded); err != nil {
			return 0
		}
	}
	if rate == 0 || dataSize == 0 || dataSize%block != 0 {
		return 0
	}
	return (dataSize / block) * 1000 / rate
}
