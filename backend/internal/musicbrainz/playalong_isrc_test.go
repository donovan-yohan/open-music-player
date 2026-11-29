package musicbrainz

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestPlayAlongISRCsExactSharedRead(t *testing.T) {
	for _, tc := range []struct {
		name, id, body string
		status         int
		want           []string
		wantErr        error
		wantCalls      int32
	}{
		{"exact", fixtureRecordingID, `{"id":"` + fixtureRecordingID + `","isrcs":["JPZZZ2600123","JPZZZ2600123","JPABC2600123"]}`, 200, []string{"JPZZZ2600123", "JPABC2600123"}, nil, 1},
		{"none assigned", fixtureRecordingID, `{"id":"` + fixtureRecordingID + `","isrcs":[]}`, 200, nil, nil, 1},
		{"not found", fixtureRecordingID, "", 404, nil, nil, 1},
		{"mismatch", fixtureRecordingID, `{"id":"778988a5-19b0-44bc-8fdb-dad17a3a3625","isrcs":["JPZZZ2600123"]}`, 200, nil, errPlayAlongISRCUnavailable, 1},
		{"missing array", fixtureRecordingID, `{"id":"` + fixtureRecordingID + `"}`, 200, nil, errPlayAlongISRCUnavailable, 1},
		{"invalid code", fixtureRecordingID, `{"id":"` + fixtureRecordingID + `","isrcs":["JPZZZ2600123",null]}`, 200, nil, errPlayAlongISRCUnavailable, 1},
		{"oversized", fixtureRecordingID, `{"id":"` + fixtureRecordingID + `","isrcs":[]}` + strings.Repeat(" ", playAlongISRCMaxBytes), 200, nil, errPlayAlongISRCUnavailable, 1},
		{"redirect", fixtureRecordingID, "", 302, nil, errPlayAlongISRCUnavailable, 1},
		{"rate limited", fixtureRecordingID, "", 429, nil, errPlayAlongISRCUnavailable, 1},
		{"noncanonical ID cannot dispatch", "x" + fixtureRecordingID + "x", "", 0, nil, errPlayAlongRecordingID, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			isolateFixtureBudgets(t)
			var calls atomic.Int32
			c := fixturePlayAlongClient(t, func(w http.ResponseWriter, r *http.Request) {
				calls.Add(1)
				if r.URL.Path != "/ws/2/recording/"+fixtureRecordingID || r.URL.RawQuery != "fmt=json&inc=isrcs" || r.UserAgent() != userAgent {
					t.Error("unexpected exact wire request")
				}
				w.Header().Set("Location", "/not-allowed")
				w.WriteHeader(tc.status)
				_, _ = fmt.Fprint(w, tc.body)
			})
			got, err := c.PlayAlongISRCs(context.Background(), tc.id)
			if calls.Load() != tc.wantCalls || !reflect.DeepEqual(got, tc.want) || !errors.Is(err, tc.wantErr) {
				t.Fatalf("got %v, %v, %d dispatch(es)", got, err, calls.Load())
			}
		})
	}
}

func TestPlayAlongISRCsWaitsInOrdinaryOriginBudget(t *testing.T) {
	isolateFixtureBudgets(t)
	var calls atomic.Int32
	handler := func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		if r.URL.Query().Get("inc") == "url-rels" {
			_, _ = fmt.Fprint(w, sourceRecording())
			return
		}
		_, _ = fmt.Fprint(w, `{"id":"`+fixtureRecordingID+`","isrcs":["JPZZZ2600123"]}`)
	}
	c1 := fixturePlayAlongClient(t, handler)
	c2 := fixturePlayAlongClient(t, handler)
	if _, err := c1.doRequest(context.Background(), baseURL+"/recording/"+fixtureRecordingID+"?fmt=json&inc=url-rels"); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	if codes, err := c2.PlayAlongISRCs(ctx, fixtureRecordingID); codes != nil || !errors.Is(err, context.DeadlineExceeded) || calls.Load() != 1 {
		t.Fatalf("bypassed shared origin budget: codes=%v err=%v calls=%d", codes, err, calls.Load())
	}
	if got, err := c2.PlayAlongISRCs(context.Background(), fixtureRecordingID); !reflect.DeepEqual(got, []string{"JPZZZ2600123"}) || err != nil || calls.Load() != 2 {
		t.Fatalf("did not recover from budget cancellation: %v %v calls=%d", got, err, calls.Load())
	}
}

// Remap only transport routing in the fixture. The production client and
// shared origin limiter still see the actual configured MusicBrainz URL.
func fixturePlayAlongClient(t *testing.T, handler http.HandlerFunc) *Client {
	t.Helper()
	s := httptest.NewTLSServer(handler)
	t.Cleanup(s.Close)
	u, err := url.Parse(s.URL)
	if err != nil {
		t.Fatal(err)
	}
	return NewClientWithTransport(nil, fixtureTransport(func(req *http.Request) (*http.Response, error) {
		if req.URL.Scheme != "https" || req.URL.Host != "musicbrainz.org" {
			t.Error("unexpected upstream origin")
		}
		clone := req.Clone(req.Context())
		clone.URL.Scheme, clone.URL.Host = u.Scheme, u.Host
		return s.Client().Transport.RoundTrip(clone)
	}))
}
