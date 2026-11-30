package storage

import (
	"context"
	"errors"
	"io"
	"net/http"

	"github.com/minio/minio-go/v7"
)

// OpenPlaybackSource eagerly opens a full GET on the configured internal
// origin. Its size is from that GET, not a separate StatObject. The caller
// owns the response body and must observe EOF and close it to complete a read.
func (c *Client) OpenPlaybackSource(ctx context.Context, key string, expectedSize int64) (io.ReadCloser, int64, error) {
	ctx, cancel := context.WithCancel(ctx)
	ctx = context.WithValue(ctx, playbackSourceGETKey{}, playbackSourceGET{expectedSize, cancel})
	body, info, _, err := (minio.Core{Client: c.client}).GetObject(ctx, c.bucket, key, minio.GetObjectOptions{})
	if err != nil {
		cancel()
		return nil, 0, err
	}
	return playbackSourceBody{body, cancel}, info.Size, nil
}

type playbackSourceGETKey struct{}
type playbackSourceGET struct {
	size   int64
	cancel context.CancelFunc
}

type playbackSourceBody struct {
	io.ReadCloser
	cancel context.CancelFunc
}

func (b playbackSourceBody) Close() error {
	defer b.cancel()
	return b.ReadCloser.Close()
}

type playbackSourceReadTransport struct{ http.RoundTripper }

var errUnexpectedPlaybackSourceResponse = errors.New("unexpected playback source GET response")

func (t playbackSourceReadTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	resp, err := t.RoundTripper.RoundTrip(req)
	proof, requested := req.Context().Value(playbackSourceGETKey{}).(playbackSourceGET)
	if err != nil || !requested {
		return resp, err
	}
	// Core accepts 206 and the SDK can drain responses it cannot use. Admit
	// only a full, length-framed response within the proof's byte budget;
	// reject before the SDK can read a different-sized payload. The admitted
	// body is unchanged, so its EOF is the HTTP response's real completion.
	if resp.StatusCode != http.StatusOK || resp.ContentLength != proof.size ||
		len(resp.Header.Values("Content-Range")) != 0 {
		proof.cancel() // Do not retry a response rejected on metadata.
		_ = resp.Body.Close()
		return nil, errUnexpectedPlaybackSourceResponse
	}
	return resp, nil
}
