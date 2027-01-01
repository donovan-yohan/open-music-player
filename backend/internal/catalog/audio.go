package catalog

import (
	"context"
	"crypto/sha256"
	"fmt"
	"io"
	"time"

	"github.com/openmusicplayer/backend/internal/storage"
)

const MaxSongBytes = 10000000

// Audio is internal custody evidence; it is never a client response.
type Audio struct {
	SourceID, RecordingID, Key, SHA256 string
	Size                               int64
	Rate, Frames                       int
	CanSave                            bool
	Expires                            time.Time
}

type AudioStore interface {
	GetObject(context.Context, string) (io.ReadCloser, *storage.ObjectInfo, error)
}

func Inspect(data []byte, expected string) (rate, frames int, err error) {
	if len(data) < 1 || len(data) > MaxSongBytes || fmt.Sprintf("sha256:%x", sha256.Sum256(data)) != expected {
		return 0, 0, ErrChanged
	}
	return songExtent(data)
}

func (a Audio) Read(ctx context.Context, s AudioStore) ([]byte, error) {
	if !time.Now().Before(a.Expires) {
		return nil, ErrNotFound
	}
	return a.readFile(ctx, s)
}

func (a Audio) readFile(ctx context.Context, s AudioStore) ([]byte, error) {
	if (!storage.IsCatalogKey(a.Key) && !downloadMP3(a.Key)) || a.Size < 1 || a.Size > MaxSongBytes {
		return nil, ErrNotFound
	}
	obj, info, err := s.GetObject(ctx, a.Key)
	if err != nil {
		return nil, ErrUnavailable
	}
	defer obj.Close()
	if info == nil || info.Size != a.Size {
		return nil, ErrChanged
	}
	// Do not expose even the first packet until size, digest and gapless extent
	// agree. The HTTP layer also checks the grant again after this storage read.
	data := make([]byte, a.Size+1)
	n, err := io.ReadFull(obj, data)
	if err != io.ErrUnexpectedEOF || int64(n) != a.Size || ctx.Err() != nil {
		return nil, ErrUnavailable
	}
	inspect := Inspect
	if downloadMP3(a.Key) {
		inspect = InspectDownload
	}
	rate, frames, err := inspect(data[:n], a.SHA256)
	if err != nil || rate != a.Rate || frames != a.Frames {
		return nil, ErrChanged
	}
	return data[:n], nil
}
