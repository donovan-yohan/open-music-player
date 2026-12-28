// Package catalogtest builds small, complete exports for isolated catalog tests.
package catalogtest

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"time"

	"github.com/openmusicplayer/backend/internal/catalog"
)

func Feed(from, seq int64, records ...catalog.Record) []byte {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	kind := "snapshot"
	if from > 0 {
		kind = "delta"
	}
	if err := enc.Encode(catalog.Header{Format: catalog.FeedFormat, Schema: catalog.MusicBrainzSchema, Kind: kind, From: from, Revision: catalog.Revision{Sequence: seq, AsOf: time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC).Add(time.Duration(seq) * time.Hour)}}); err != nil {
		panic(err)
	}
	for _, r := range records {
		if err := enc.Encode(r); err != nil {
			panic(err)
		}
	}
	fmt.Fprintf(&buf, "{\"end\":true,\"count\":%d,\"sha256\":\"%x\"}\n", len(records), sha256.Sum256(buf.Bytes()))
	return buf.Bytes()
}
