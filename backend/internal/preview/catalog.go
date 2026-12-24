// Package preview serves temporary Discover clips without importing tracks.
package preview

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
	"unicode"

	"github.com/openmusicplayer/backend/internal/validators"
)

const (
	maxClipBytes     = 2 * 1024 * 1024
	maxManifestBytes = 256 * 1024
	maxEntries       = 256
	maxURLBytes      = 4096
	maxSeconds       = 30
	maxConcurrent    = 4
)

var (
	clipName = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9_-]{0,79}\.mp3$`)

	errManifest = errors.New("invalid preview manifest")
	errFile     = errors.New("invalid preview file")
)

type clip struct {
	filename     string
	length       int
	digest       [sha256.Size]byte
	rate, frames int
	expiresAt    time.Time
}

// Catalog owns one configured preview source and the shared request limit.
// A nil Catalog is disabled. Neither source writes to the Library.
type Catalog struct {
	dir    string
	clips  map[string]clip
	active chan struct{}
	fetch  func(context.Context, string) ([]byte, error)
	song   func(context.Context, string, *songWriter) error
}

// Configure selects one preview source at startup. Do not fall back to fetching
// after a mounted clip is removed or expires.
func Configure(dir, onDemand string) (*Catalog, error) {
	switch onDemand {
	case "", "false":
		return Load(dir)
	case "true":
		if dir != "" {
			return nil, errors.New("mounted and on-demand preview modes are mutually exclusive")
		}
		adapter, err := newYTDLPPreview()
		if err != nil {
			return nil, err
		}
		return &Catalog{active: make(chan struct{}, maxConcurrent), fetch: adapter.fetch, song: adapter.streamSong}, nil
	default:
		return nil, errors.New("DISCOVERY_PREVIEW_ON_DEMAND must be true or false")
	}
}

// Load reads manifest.json once from an absolute, trusted local mount (empty
// disables preview). A malformed manifest admits nothing. Error text never
// includes config paths, source identities or rights records.
func Load(dir string) (*Catalog, error) {
	if dir == "" {
		return nil, nil
	}
	if !filepath.IsAbs(dir) || filepath.Clean(dir) != dir {
		return nil, errors.New("preview directory must be a clean absolute path")
	}
	data, err := readLocal(context.Background(), dir, "manifest.json", maxManifestBytes, 0)
	if err != nil {
		return nil, errors.New("preview manifest cannot be read within bounds")
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	if token, err := dec.Token(); err != nil || token != json.Delim('[') {
		return nil, errManifest
	}
	clips := make(map[string]clip)
	for dec.More() {
		if len(clips) == maxEntries {
			return nil, errManifest
		}
		key, c, err := decodeClip(dec)
		if _, duplicate := clips[key]; err != nil || duplicate {
			return nil, fmt.Errorf("invalid preview manifest entry %d", len(clips)+1)
		}
		clips[key] = c
	}
	if token, err := dec.Token(); err != nil || token != json.Delim(']') || !atEOF(dec) {
		return nil, errManifest
	}
	return &Catalog{dir: dir, clips: clips, active: make(chan struct{}, maxConcurrent)}, nil
}

func decodeClip(dec *json.Decoder) (string, clip, error) {
	var c clip
	var key, digest, rightsRef, attribution string
	// A JSON null is not a valid offset, including for a clip starting at zero.
	var offset *int64
	if !decodeObject(dec, map[string]any{
		"url": &key, "file": &c.filename, "length": &c.length, "sha256": &digest,
		"sampleRate": &c.rate, "frames": &c.frames, "excerptStartFrames": &offset,
		"rightsRef": &rightsRef, "attribution": &attribution, "expiresAt": &c.expiresAt,
	}) || canonicalSource(parseSource(key)) == validators.SourceUnknown || !clipName.MatchString(c.filename) ||
		c.length < 1 || c.length > maxClipBytes || (c.rate != 44100 && c.rate != 48000) ||
		c.frames < 1 || c.frames > maxSeconds*c.rate || offset == nil || *offset < 0 ||
		!validProvenance(rightsRef) || !validProvenance(attribution) || c.expiresAt.IsZero() ||
		len(digest) != hex.EncodedLen(len(c.digest)) {
		return "", clip{}, errManifest
	}
	if _, err := hex.Decode(c.digest[:], []byte(digest)); err != nil {
		return "", clip{}, errManifest
	}
	return key, c, nil
}

func validProvenance(s string) bool {
	return len(s) <= 512 && strings.TrimSpace(s) != "" && strings.IndexFunc(s, unicode.IsControl) < 0
}

// decodeObject requires each declared field exactly once, with no case folding.
// The map is local to this decode and is consumed as fields arrive.
func decodeObject(dec *json.Decoder, fields map[string]any) bool {
	if token, err := dec.Token(); err != nil || token != json.Delim('{') {
		return false
	}
	for dec.More() {
		token, err := dec.Token()
		name, ok := token.(string)
		if err != nil || !ok || fields[name] == nil || dec.Decode(fields[name]) != nil {
			return false
		}
		delete(fields, name)
	}
	token, err := dec.Token()
	return err == nil && token == json.Delim('}') && len(fields) == 0
}

func atEOF(dec *json.Decoder) bool {
	_, err := dec.Token()
	return err == io.EOF
}

// readLocal takes only fixed or manifest-admitted basenames. Root confines
// resolution even if a leaf changes between checks. O_NONBLOCK prevents a
// swapped FIFO from blocking open; fstat checks the file actually opened.
// Operators must supply a trusted local filesystem, not special mounts.
func readLocal(ctx context.Context, dir, name string, max, exact int) ([]byte, error) {
	root, err := os.OpenRoot(dir)
	if err != nil {
		return nil, err
	}
	defer root.Close()
	before, err := root.Lstat(name)
	if err != nil || !before.Mode().IsRegular() || ctx.Err() != nil {
		return nil, errFile
	}
	f, err := root.OpenFile(name, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || !os.SameFile(before, info) ||
		info.Size() < 1 || info.Size() > int64(max) || (exact > 0 && info.Size() != int64(exact)) {
		return nil, errFile
	}
	// Check EOF without reading an unbounded file, even if the mount changes.
	data := make([]byte, int(info.Size())+1)
	for off := 0; off < len(data); {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		n, err := f.Read(data[off:min(off+32*1024, len(data))])
		off += n
		if err == io.EOF && off == len(data)-1 {
			return data[:off], nil
		}
		if err != nil || n == 0 {
			return nil, errFile
		}
	}
	return nil, errFile
}
