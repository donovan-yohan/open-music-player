package storage

import (
	"bytes"
	"errors"
	"io"
	"net/http"
	"strings"
	"testing"

	"github.com/minio/minio-go/v7"
)

func TestDownloadSourcePutCreatesOnceAndCannotUseLegacyKey(t *testing.T) {
	// Above the default multipart threshold, the create must still be one
	// conditional request, rather than a multipart completion without a guard.
	original := bytes.Repeat([]byte{0x21, 0x42}, (8<<20)+1)
	changed := bytes.Repeat([]byte{0x62, 0x8f}, len(original)/2)
	first, retry := NewDownloadSourceKey(".wav"), NewDownloadSourceKey(".wav")
	if first == retry {
		t.Fatal("retry did not get its own object key")
	}
	const mediaType = "audio/wav"
	calls := 0
	client := newPutFixture(t, func(req *http.Request) (*http.Response, error) {
		calls++
		key := first
		if calls >= 3 {
			key = retry
		}
		if req.Method != http.MethodPut || req.URL.Host != putFixtureEndpoint || req.URL.Path != "/"+putFixtureBucket+"/"+key ||
			req.URL.RawQuery != "" || req.ContentLength != int64(len(original)) || req.GetBody != nil ||
			req.Header.Get("If-None-Match") != "*" || req.Header.Get("Content-Type") != mediaType ||
			!strings.Contains(req.Header.Get("Authorization"), "if-none-match") {
			t.Fatal("download did not send one signed create-only Put to the intended key")
		}
		switch calls {
		case 1:
			putFixtureBody(t, req, original)
			return putFixtureReply(req, http.StatusOK, ""), nil
		case 2:
			return putFixtureReply(req, http.StatusPreconditionFailed, "PreconditionFailed"), nil
		case 3:
			putFixtureBody(t, req, changed)
			return nil, io.ErrUnexpectedEOF // body sent, acknowledgement lost
		default:
			t.Fatal("unexpected write or SDK replay")
			return nil, io.ErrUnexpectedEOF
		}
	})
	ctx := putFixtureContext(t)
	size := int64(len(original))
	if err := client.PutDownloadObject(ctx, "tracks/youtube/legacy.wav", bytes.NewReader(changed), size, mediaType); err == nil || calls != 0 {
		t.Fatal("download storage admitted a retry into the legacy namespace")
	}
	if err := client.PutObject(ctx, first, bytes.NewReader(changed), size, mediaType); err == nil || calls != 0 {
		t.Fatal("unconditional storage Put bypassed download custody")
	}
	if err := client.PutDownloadObject(ctx, first, bytes.NewReader(original), size, mediaType); err != nil || calls != 1 {
		t.Fatalf("first download was not acknowledged exactly once: calls=%d err=%v", calls, err)
	}
	var response minio.ErrorResponse
	if err := client.PutDownloadObject(ctx, first, bytes.NewReader(changed), size, mediaType); !errors.As(err, &response) || response.StatusCode != http.StatusPreconditionFailed || calls != 2 {
		t.Fatalf("reused key was not refused once: calls=%d err=%v", calls, err)
	}
	if err := client.PutDownloadObject(ctx, retry, bytes.NewReader(changed), size, mediaType); err == nil || calls != 3 || ctx.Err() != nil {
		t.Fatalf("lost ACK was accepted or replayed: calls=%d err=%v", calls, err)
	}
}
