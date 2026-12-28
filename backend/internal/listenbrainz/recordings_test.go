package listenbrainz

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
)

func TestRecordingNeighborsPinnedAndBounded(t *testing.T) {
	seed, a, b := uuid.NewString(), uuid.NewString(), uuid.NewString()
	row := `{"reference_mbid":"` + seed + `","recording_mbid":"` + a + `","score":5}`
	for name, body := range map[string]string{
		"wrong seed":          strings.Replace(row, seed, b, 1),
		"self":                strings.Replace(row, a, seed, 1),
		"bad id":              strings.Replace(row, a, "bad", 1),
		"zero score":          strings.Replace(row, ":5", ":0", 1),
		"different algorithm": strings.Replace(row, "{", `{"algorithm":"other",`, 1),
		"too many":            strings.Repeat(row+",", 100) + row,
		"null":                "null",
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := parseRecordingNeighbors(seed, []byte("["+body+"]")); !errors.Is(err, ErrBadPayload) {
				t.Fatalf("accepted malformed graph: %v", err)
			}
		})
	}
	outbound := 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/elsewhere" {
			t.Error("followed redirect")
			return
		}
		q := r.URL.Query()
		if r.Method != "GET" || r.URL.Path != "/similar-recordings/json" || len(q) != 2 || q.Get("recording_mbids") != seed || q.Get("algorithm") != catalog.RecordingAlgorithm || r.Header.Get("Authorization") != "" {
			t.Error("incorrect public metadata request")
		}
		outbound++
		switch outbound {
		case 1:
			fmt.Fprintf(w, `[%s,{"reference_mbid":%q,"recording_mbid":%q,"score":12,"recording_name":"not authority"},%s]`, row, seed, b, row)
		case 2:
			http.Redirect(w, r, "/elsewhere", http.StatusTemporaryRedirect)
		case 3:
			fmt.Fprint(w, "[]"+strings.Repeat(" ", maxResponseBytes))
		case 4:
			w.WriteHeader(429)
		default:
			t.Error("unexpected request")
		}
	}))
	defer server.Close()
	c := NewClientWithBaseURL(server.URL)
	if _, err := c.RecordingNeighbors(context.Background(), "bad"); err == nil {
		t.Fatal("accepted bad seed")
	}
	got, err := c.RecordingNeighbors(context.Background(), seed)
	if err != nil || got.MBID != seed || got.RetrievedAt.IsZero() || !slices.Equal(got.Related, []string{b, a}) {
		t.Fatalf("wrong order: %+v %v", got, err)
	}
	for _, want := range []error{ErrUpstreamStatus, ErrBadPayload, ErrRateLimited} {
		if _, err := c.RecordingNeighbors(context.Background(), seed); !errors.Is(err, want) {
			t.Fatalf("want %v, got %v", want, err)
		}
	}
}
