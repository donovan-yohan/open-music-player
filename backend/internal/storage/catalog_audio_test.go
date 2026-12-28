package storage

import (
	"bytes"
	"io"
	"net/http"
	"testing"
)

func TestCatalogObjectCannotBeOverwrittenOrReplayed(t *testing.T) {
	key := NewCatalogKey()
	ctx := putFixtureContext(t)
	data := []byte("synthetic fixture")
	if key == NewCatalogKey() || !IsCatalogKey(key) || IsCatalogKey(NewDownloadSourceKey("mp3")) {
		t.Fatal("catalog and download identities must not overlap")
	}
	writes := 0
	c := newPutFixture(t, func(req *http.Request) (*http.Response, error) {
		if req.Header.Get("If-None-Match") != "*" || req.Method != "PUT" || req.URL.Path != "/"+putFixtureBucket+"/"+key || req.GetBody != nil {
			t.Fatal("missing conditional create")
		}
		writes++
		putFixtureBody(t, req, data)
		return nil, io.ErrUnexpectedEOF
	})
	if c.PutObject(ctx, key, bytes.NewReader(data), int64(len(data)), "audio/mpeg") == nil || c.PutPrivateImportObject(ctx, key, bytes.NewReader(data), int64(len(data))) == nil || c.PutCatalogObject(ctx, "private/example.mp3", data) == nil || writes != 0 {
		t.Fatal("unrelated object namespace admitted")
	}
	if err := c.PutCatalogObject(ctx, key, data); err == nil || writes != 1 {
		t.Fatal("uncertain write was accepted or retried", writes)
	}
}
