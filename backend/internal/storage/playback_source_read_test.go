package storage

import (
	"context"
	"encoding/binary"
	"io"
	"net/http"
	"strconv"
	"strings"
	"testing"
	"time"
)

func TestOpenPlaybackSourceOwnsGETResponse(t *testing.T) {
	const key = "download-source/v1/2259683e-10ce-4047-bf3f-21957b4508e4.wav"
	// Eight complete frames of 8 kHz mono PCM16.
	wav := []byte("RIFF\x00\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x40\x1f\x00\x00\x80\x3e\x00\x00\x02\x00\x10\x00data\x10\x00\x00\x00" + strings.Repeat("\x00", 16))
	binary.LittleEndian.PutUint32(wav[4:], uint32(len(wav)-8))
	size := int64(len(wav))
	for _, tc := range []struct {
		name     string
		expected int64
	}{
		{name: "caller owns matching response", expected: size},
		{name: "otherwise valid GET disagrees with expected size", expected: size + 2},
	} {
		t.Run(tc.name, func(t *testing.T) {
			body := &trackedAbsenceBody{Reader: strings.NewReader(string(wav))}
			var calls int
			var getCtx context.Context
			client := newPutFixture(t, func(req *http.Request) (*http.Response, error) {
				calls++
				getCtx = req.Context()
				if req.Method != http.MethodGet || req.URL.Host != putFixtureEndpoint || req.URL.Path != "/"+putFixtureBucket+"/"+key ||
					req.URL.RawQuery != "" || req.Header.Get("Range") != "" || req.Header.Get("Authorization") == "" {
					t.Fatal("expected a signed full GET on the exact internal key")
				}
				return &http.Response{
					StatusCode: http.StatusOK, ContentLength: size, Body: body,
					Header: http.Header{
						"Content-Length": {strconv.FormatInt(size, 10)},
						"Last-Modified":  {time.Unix(0, 0).UTC().Format(http.TimeFormat)},
					},
				}, nil
			})
			parent := putFixtureContext(t)
			opened, gotSize, err := client.OpenPlaybackSource(parent, key, tc.expected)
			if calls != 1 || body.n != 0 || body.eof || parent.Err() != nil {
				t.Fatalf("eager GET ownership: calls=%d read=%d EOF=%t parent=%v", calls, body.n, body.eof, parent.Err())
			}
			if tc.expected != size {
				if err == nil || opened != nil || body.closes != 1 || getCtx.Err() == nil {
					t.Fatalf("disagreed GET was not closed and refused: err=%v opened=%t closes=%d", err, opened != nil, body.closes)
				}
				return
			}
			if err != nil || opened == nil || gotSize != size || body.closes != 0 || getCtx.Err() != nil {
				t.Fatalf("matching GET lost response ownership: err=%v size=%d closes=%d", err, gotSize, body.closes)
			}
			got, readErr := io.ReadAll(opened)
			closeErr := opened.Close()
			if readErr != nil || closeErr != nil || string(got) != string(wav) || !body.eof || body.closes != 1 || getCtx.Err() == nil || parent.Err() != nil {
				t.Fatalf("matching GET settlement: read=%v close=%v EOF=%t closes=%d parent=%v", readErr, closeErr, body.eof, body.closes, parent.Err())
			}
		})
	}
}
