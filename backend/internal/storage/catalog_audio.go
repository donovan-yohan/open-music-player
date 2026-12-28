package storage

import (
	"bytes"
	"context"
	"errors"
	"strings"

	"github.com/google/uuid"
)

const catalogAudioPrefix = "catalog-audio/v1/"

// Catalog objects come from explicit operator intake, not download jobs or
// private files. The application never replaces a stored copy at the same key.
func NewCatalogKey() string { return catalogAudioPrefix + uuid.NewString() + ".mp3" }
func IsCatalogKey(key string) bool {
	name, ok := strings.CutPrefix(key, catalogAudioPrefix)
	if !ok {
		return false
	}
	id, ok := strings.CutSuffix(name, ".mp3")
	if !ok {
		return false
	}
	parsed, err := uuid.Parse(id)
	return err == nil && parsed.Version() == 4 && parsed.Variant() == uuid.RFC4122 && id == parsed.String()
}

// VerifyCatalogObjectAbsent is diagnostic evidence, not permission to write
// again. Only an exact missing-key response for our reserved key qualifies.
func (c *Client) VerifyCatalogObjectAbsent(ctx context.Context, key string) bool {
	return IsCatalogKey(key) && c.verifyExactAbsence(ctx, key)
}

func (c *Client) PutCatalogObject(ctx context.Context, key string, data []byte) error {
	if !IsCatalogKey(key) || len(data) < 1 || len(data) > 10000000 {
		return errors.New("invalid catalog object")
	}
	if err := c.putObjectOnce(ctx, key, bytes.NewReader(data), int64(len(data)), "audio/mpeg"); err != nil {
		return errors.New("catalog upload not acknowledged")
	}
	return nil
}
