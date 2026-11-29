package storage

import (
	"context"
	"fmt"
	"io"
	"regexp"
	"strings"

	"github.com/google/uuid"
)

// No legacy downloads or other audio producers write in this namespace.
const downloadSourcePrefix = "download-source/v1/"

var downloadSourceExtension = regexp.MustCompile(`^[a-z0-9]{1,16}$`)

// NewDownloadSourceKey issues a fresh object name for each upload attempt,
// independent of a job ID or retry count (both can be replayed).
func NewDownloadSourceKey(extension string) string {
	extension = strings.ToLower(strings.TrimPrefix(extension, "."))
	if !downloadSourceExtension.MatchString(extension) {
		extension = "bin"
	}
	return downloadSourcePrefix + uuid.NewString() + "." + extension
}

// IsDownloadSourceKey identifies keys owned by the create-only download path.
func IsDownloadSourceKey(key string) bool {
	name, ok := strings.CutPrefix(key, downloadSourcePrefix)
	if !ok {
		return false
	}
	id, ext, ok := strings.Cut(name, ".")
	if !ok || !downloadSourceExtension.MatchString(ext) {
		return false
	}
	parsed, err := uuid.Parse(id)
	return err == nil && parsed.Version() == 4 && parsed.Variant() == uuid.RFC4122 && parsed.String() == id
}

// PutDownloadObject creates one candidate. A failed or lost ACK does not
// authorize replay at this key; the next processor attempt uses a fresh key.
func (c *Client) PutDownloadObject(ctx context.Context, key string, reader io.Reader, size int64, contentType string) error {
	if !IsDownloadSourceKey(key) {
		return fmt.Errorf("invalid download source key")
	}
	if err := c.putObjectOnce(ctx, key, reader, size, contentType); err != nil {
		return fmt.Errorf("failed to create download object: %w", err)
	}
	return nil
}

// DeleteDownloadObject is only for a fresh, positively acknowledged object
// whose owning attempt has definitively lost track creation to another key.
func (c *Client) DeleteDownloadObject(ctx context.Context, key string) error {
	if !IsDownloadSourceKey(key) {
		return fmt.Errorf("invalid download source key")
	}
	return c.DeleteObject(ctx, key)
}
