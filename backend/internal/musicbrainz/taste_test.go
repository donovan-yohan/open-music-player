package musicbrainz

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
)

func TestTasteArtistSearchPrivateProjection(t *testing.T) {
	isolateFixtureBudgets(t)
	id := uuid.New()
	day := time.Date(2026, 3, 4, 0, 0, 0, 0, time.UTC)
	calls := 0
	c := NewClientWithTransport(nil, fixtureTransport(func(req *http.Request) (*http.Response, error) {
		calls++
		q := req.URL.Query()
		if q.Get("query") != "(arid:"+id.String()+") AND firstreleasedate:[2026-02-04 TO 2026-03-04]" || q.Get("limit") != "80" || q.Get("offset") != "0" || len(q) != 4 || req.Header.Get("Authorization") != "" || req.GetBody != nil || req.Body == nil {
			t.Fatalf("private query: %v", q)
		}
		body := fmt.Sprintf(`{"count":2,"recordings":[{"id":"studio","title":"Wind","first-release-date":"2026-02-09","artist-credit":[{"artist":{"id":%q,"name":"Lake"}}],"releases":[{"date":"2026-02-14"}]},{"id":"other","title":"Hi","artist-credit":[{"artist":{"id":%q,"name":"Lake"}},{"artist":{"name":"Someone"}}]}]}`, id.String(), id.String())
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(body))}, nil
	}))
	admit := func(context.Context) error { return nil }
	for _, ids := range [][]uuid.UUID{nil, {uuid.Nil}, {id, id, id, id}} {
		if _, err := c.SearchTasteRecordings(context.Background(), ids, day, day, admit); err == nil {
			t.Fatal("invalid query dispatched")
		}
	}
	out, err := c.SearchTasteRecordings(context.Background(), []uuid.UUID{id}, day.AddDate(0, -1, 0), day, admit)
	if err != nil || calls != 1 || len(out) != 2 || out[0].ArtistID != id.String() || out[0].FirstReleaseDate != "2026-02-09" || out[1].ArtistID != "" {
		t.Fatalf("%+v %v calls=%d", out, err, calls)
	}
}

func TestTasteMatchNeedsTheCompleteRecordingPage(t *testing.T) {
	isolateFixtureBudgets(t)
	artist := uuid.NewString()
	row := fmt.Sprintf(`{"id":%q,"title":"Paper","artist-credit":[{"artist":{"id":%q,"name":"Glass Piers"}}]}`, uuid.NewString(), artist)
	count := localEnrichmentLimit + 1
	c := NewClientWithTransport(nil, fixtureTransport(func(req *http.Request) (*http.Response, error) {
		body := fmt.Sprintf(`{"count":%d,"recordings":[%s]}`, count, strings.Repeat(row+",", localEnrichmentLimit-1)+row)
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(body))}, nil
	}))
	admit := func(context.Context) error { return nil }
	if rows, err := c.SearchTasteMatch(t.Context(), "Paper", "Glass Piers", admit); err != nil || len(rows) != 0 {
		t.Fatalf("an unseen row could name another artist: %d results, %v", len(rows), err)
	}
	if rows, err := c.SearchLocalEnrichment(t.Context(), "Paper", "Glass Piers"); err != nil || len(rows) != localEnrichmentLimit {
		t.Fatalf("manual lookup lost its first page: %d results, %v", len(rows), err)
	}
	count = localEnrichmentLimit
	if rows, err := c.SearchTasteMatch(t.Context(), "Paper", "Glass Piers", admit); err != nil || len(rows) != count || rows[0].ArtistID != artist {
		t.Fatalf("complete page lost: %d results, %v", len(rows), err)
	}
}

func TestTastePrivateSearchChecksAfterPacing(t *testing.T) {
	isolateFixtureBudgets(t)
	dispatches := 0
	c := NewClientWithTransport(nil, fixtureTransport(func(req *http.Request) (*http.Response, error) {
		dispatches++
		return nil, fmt.Errorf("unexpected dispatch")
	}))
	denied := fmt.Errorf("revoked")
	checks := 0
	admit := func(context.Context) error {
		providerBudgets.Lock()
		defer providerBudgets.Unlock()
		for _, origin := range providerBudgets.origins {
			if len(origin.slot) == 1 {
				checks++
				return denied
			}
		}
		t.Fatal("permission checked outside the pacing slot")
		return nil
	}
	_, matchErr := c.SearchTasteMatch(context.Background(), "title", "artist", admit)
	_, feedErr := c.SearchTasteRecordings(context.Background(), []uuid.UUID{uuid.New()}, time.Time{}, time.Time{}, admit)
	if matchErr != denied || feedErr != denied || checks != 2 || dispatches != 0 {
		t.Fatalf("match=%v feed=%v checks=%d dispatches=%d", matchErr, feedErr, checks, dispatches)
	}
}
