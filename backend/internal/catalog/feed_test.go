package catalog

import (
	"crypto/sha256"
	"fmt"
	"strings"
	"testing"
)

const (
	header = `{"format":"soundq-catalog-v1","schema":31,"kind":"snapshot","from":0,"sequence":12,"asOf":"2026-05-21T12:00:00Z"}`
	record = `{"kind":"song","mbid":"929ea9e2-79b7-4400-bc34-fe09fecc53c6","title":"Foster","releaseDate":"2024-02-29","durationMs":120000}`
)

func batch(h string, rows ...string) string {
	body := strings.Join(append([]string{h}, rows...), "\n") + "\n"
	return body + fmt.Sprintf("{\"end\":true,\"count\":%d,\"sha256\":\"%x\"}\n", len(rows), sha256.Sum256([]byte(body)))
}
func TestCatalogFeedIntegrity(t *testing.T) {
	valid := batch(header, record)
	delta := strings.NewReplacer("snapshot", "delta", `"from":0`, `"from":11`).Replace(header)
	tombstone := `{"kind":"song","mbid":"929ea9e2-79b7-4400-bc34-fe09fecc53c6","deleted":true}`
	for label, input := range map[string]string{"snapshot": valid, "delta": batch(delta, tombstone), "no relevant changes": batch(delta)} {
		f, err := NewFeed(strings.NewReader(input))
		if err != nil {
			t.Fatal(label, err)
		}
		var seen []Record
		if err = f.Read(func(r Record) error { seen = append(seen, r); return nil }); err != nil {
			t.Fatal(label, err)
		}
		if f.Sequence != 12 || len(f.Digest) != 64 || int64(len(seen)) != f.Count {
			t.Fatalf("%s: bad proof: %+v", label, f)
		}
		if label == "snapshot" && (len(seen) != 1 || seen[0].Title != "Foster") {
			t.Fatal(seen)
		}
		if label == "delta" && (len(seen) != 1 || !seen[0].Deleted) {
			t.Fatal(seen)
		}
	}
	for label, input := range map[string]string{
		"missing footer": header + "\n" + record + "\n", "trailing payload": valid + "{}\n", "wrong count": strings.Replace(valid, `"count":1`, `"count":2`, 1),
		"corruption": strings.Replace(valid, "Foster", "Poster", 1), "missing LF": strings.TrimSuffix(valid, "\n"), "empty snapshot": batch(header),
		"nil id":       batch(header, strings.Replace(record, "929ea9e2-79b7-4400-bc34-fe09fecc53c6", "00000000-0000-0000-0000-000000000000", 1)),
		"invalid date": batch(header, strings.Replace(record, "2024-02-29", "2023-02-29", 1)), "bad schema": batch(strings.Replace(header, "31", "32", 1), record),
		"invalid URL":    batch(header, strings.Replace(record, "{", `{"sourceUrls":["https://wrong.invalid"],`, 1)),
		"account fields": batch(header, strings.Replace(record, "{", `{"trackId":1,`, 1)), "undeclared change": batch(header, tombstone),
		"bad base": batch(strings.Replace(delta, `"from":11`, `"from":12`, 1), record), "tombstone with body": batch(delta, strings.Replace(record, "{", `{"deleted":true,`, 1)),
		"oversize": batch(header, strings.Replace(record, "Foster", strings.Repeat("a", 1<<20), 1)),
	} {
		f, err := NewFeed(strings.NewReader(input))
		if err == nil {
			err = f.Read(func(Record) error { return nil })
		}
		if err == nil {
			t.Error("accepted " + label)
		}
	}
}
