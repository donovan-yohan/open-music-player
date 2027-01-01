package catalog

import (
	"context"
	"crypto/sha256"
	"fmt"
	"strings"

	"github.com/openmusicplayer/backend/internal/preview"
	"github.com/openmusicplayer/backend/internal/storage"
)

// Download is a verified full file, not permission to play, save or recommend
// it. There is deliberately no user, recording, grant or provider URL here.
type Download struct {
	Key, SHA256               string
	Size                      int64
	Rate, Frames, BitrateKbps int
	// Internal transfer evidence only. No provider metadata or listener URL.
	LyricProofHash string `json:"-"`
	LyricStreamMS  int    `json:"-"`
}

func downloadTolerance(ms int) int { return min(ms/50, 2000) }

// CompatibleLengths rejects disjoint recording and listing intervals before a
// transfer. A whole-second listing rounded up can be less than one second
// longer than the audio. The recording tolerance itself does not change.
func CompatibleLengths(recording, listing int, roundedUp bool) bool {
	if recording <= 0 || listing <= 0 {
		return false
	}
	if roundedUp && listing > recording && listing-recording < 1000+downloadTolerance(recording) {
		return true
	}
	return max(recording, listing)-min(recording, listing) <= downloadTolerance(recording)+downloadTolerance(listing)
}

func (d Download) Matches(ms int) bool {
	delta := int64(ms)*int64(d.Rate) - int64(d.Frames)*1000
	tolerance := int64(downloadTolerance(ms)) * int64(d.Rate)
	return ms > 0 && d.Rate > 0 && d.Frames > 0 && delta >= -tolerance && delta <= tolerance
}

func (d Download) Verify(ctx context.Context, objects AudioStore) error {
	if !downloadMP3(d.Key) {
		return ErrInvalid
	}
	_, err := (Audio{Key: d.Key, SHA256: d.SHA256, Size: d.Size, Rate: d.Rate, Frames: d.Frames}).readFile(ctx, objects)
	return err
}

func downloadMP3(key string) bool {
	return strings.HasSuffix(key, ".mp3") && storage.IsDownloadSourceKey(key)
}

// yt-dlp's complete MP3 can include tags outside the MPEG stream. Hash the
// whole object. Only skip well-bounded tags for the Xing/packet extent check;
// never strip, re-encode or pad the master to fit a playback request.
func InspectDownload(data []byte, expected string) (int, int, error) {
	if len(data) < 1 || len(data) > MaxSongBytes || fmt.Sprintf("sha256:%x", sha256.Sum256(data)) != expected {
		return 0, 0, ErrChanged
	}
	if len(data) >= 10 && string(data[:3]) == "ID3" {
		if data[3] < 2 || data[3] > 4 {
			return 0, 0, ErrInvalid
		}
		n := 0
		for _, b := range data[6:10] {
			if b >= 128 {
				return 0, 0, ErrInvalid
			}
			n = n<<7 | int(b)
		}
		if data[3] == 4 && data[5]&16 != 0 {
			n += 10
		}
		if n+10 >= len(data) {
			return 0, 0, ErrInvalid
		}
		data = data[n+10:]
	}
	if len(data) >= 128 && string(data[len(data)-128:len(data)-125]) == "TAG" {
		data = data[:len(data)-128]
	}
	return songExtent(data)
}

func songExtent(data []byte) (int, int, error) {
	for _, rate := range []int{48000, 44100} {
		if frames := preview.FullSongFrames(data, rate); frames > 0 {
			return rate, frames, nil
		}
	}
	return 0, 0, ErrInvalid
}
