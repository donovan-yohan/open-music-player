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
	rows := make([]any, len(records))
	for i, r := range records {
		rows[i] = r
	}
	return feed(catalog.FeedFormat, from, seq, rows)
}

// Tracklists is the export that goes with a snapshot of the same sequence. Each
// row is JSON, as catalog-export writes it.
func Tracklists(seq int64, rows ...string) []byte {
	raw := make([]any, len(rows))
	for i, r := range rows {
		raw[i] = json.RawMessage(r)
	}
	return feed(catalog.TracklistFormat, 0, seq, raw)
}

func feed(format string, from, seq int64, rows []any) []byte {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	kind := "snapshot"
	if from > 0 {
		kind = "delta"
	}
	if err := enc.Encode(catalog.Header{Format: format, Schema: catalog.MusicBrainzSchema, Kind: kind, From: from, Revision: catalog.Revision{Sequence: seq, AsOf: time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC).Add(time.Duration(seq) * time.Hour)}}); err != nil {
		panic(err)
	}
	for _, r := range rows {
		if err := enc.Encode(r); err != nil {
			panic(err)
		}
	}
	fmt.Fprintf(&buf, "{\"end\":true,\"count\":%d,\"sha256\":\"%x\"}\n", len(rows), sha256.Sum256(buf.Bytes()))
	return buf.Bytes()
}
