package lyrics

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestResolve429OnlyRetriesShortBackoff(t *testing.T) {
	for _, tc := range []struct {
		name, retryAfter string
		dispatches       int32
		want             error
	}{
		{"zero", "0", 2, nil},
		{"missing", "", 2, nil},
		{"malformed", "999999999999999999999999999999x", 2, nil},
		{"long", "120", 1, ErrUnavailable},
		{"duration-overflow", "9223372037", 1, ErrUnavailable},
		{"int63-overflow", "9223372036854775808", 1, ErrUnavailable},
		{"uint64-overflow", "18446744073709551616", 1, ErrUnavailable},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var n atomic.Int32
			var firstAt atomic.Value // time.Time, including its monotonic reading
			r := fixture(t, func(w http.ResponseWriter, _ *http.Request) {
				if n.Add(1) == 1 {
					firstAt.Store(time.Now())
					if tc.retryAfter != "" {
						w.Header().Set("Retry-After", tc.retryAfter)
					}
					w.WriteHeader(429)
					return
				}
				if time.Since(firstAt.Load().(time.Time)) < fallbackRetryWait {
					t.Error("reissued before backoff")
				}
				_ = json.NewEncoder(w).Encode([]map[string]any{lrFixture(1, "Title", "Artist", "Album", 10, false, "[00:01]line", "")})
			}, nil)
			req := Request{Title: "Title", Artist: "Artist", Album: "Album", DurationMS: 10000}
			got, err := r.Resolve(context.Background(), req)
			if !errors.Is(err, tc.want) || n.Load() != tc.dispatches || (err != nil && !reflect.DeepEqual(got, Track{})) {
				t.Fatalf("track = %#v; error = %v; requests = %d", got, err, n.Load())
			}
			if tc.want != nil {
				if _, err := r.Resolve(context.Background(), req); !errors.Is(err, ErrUnavailable) || n.Load() != tc.dispatches {
					t.Fatalf("follow-up ignored Retry-After: %v, %d", err, n.Load())
				}
			}
		})
	}
}

func TestResolveInstrumentalHasNoInventedTiming(t *testing.T) {
	r := fixture(t, func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode([]map[string]any{lrFixture(1, "Étude (Instrumental)", "Artist", "Album", 10, true, "", "")})
	}, nil)
	track, err := r.Resolve(context.Background(), Request{Title: "Étude (Instrumental)", Artist: "Artist", Album: "Album", Version: "Instrumental", DurationMS: 10000})
	raw, jsonErr := json.Marshal(track)
	if err != nil || jsonErr != nil || !track.Instrumental || string(raw) != `{"provider":"lrclib","provider_id":"1","match":"metadata","instrumental":true,"lines":[]}` {
		t.Fatalf("expected explicit instrumental, no timing: %s, %v, %v", raw, err, jsonErr)
	}
}

func TestResolveMissingOrUnverifiedIDsNeverDispatchISRC(t *testing.T) {
	for _, req := range []Request{
		{Title: "T", Artist: "A", Album: "B", DurationMS: 10000, RecordingID: exampleRecording},
		{Title: "T", Artist: "A", Album: "B", DurationMS: 10000, RecordingID: strings.ToUpper(exampleRecording), Verified: true},
	} {
		var n atomic.Int32
		r := fixture(t, func(w http.ResponseWriter, req *http.Request) {
			n.Add(1)
			if req.URL.Path != "/api/search" || req.URL.Query().Has("isrc") {
				t.Error("unexpected lookup")
			}
			_, _ = fmt.Fprint(w, "[]")
		}, func(context.Context, string) ([]string, error) { t.Error("unverified lookup"); return nil, nil })
		if _, err := r.Resolve(context.Background(), req); !errors.Is(err, ErrNotFound) || n.Load() != 1 {
			t.Fatalf("err=%v dispatches=%d", err, n.Load())
		}
	}
}

func TestResolveCanceledInBodyReturnsCallerError(t *testing.T) {
	started := make(chan struct{}, 1)
	r := fixture(t, func(w http.ResponseWriter, req *http.Request) {
		w.WriteHeader(http.StatusOK)
		w.(http.Flusher).Flush()
		select {
		case started <- struct{}{}:
		default:
		}
		<-req.Context().Done()
	}, nil)
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	type response struct {
		track Track
		err   error
	}
	result := make(chan response, 1)
	go func() {
		got, err := r.Resolve(ctx, Request{Title: "T", Artist: "A", Album: "B", DurationMS: 10000})
		result <- response{got, err}
	}()
	select {
	case <-started:
		cancel()
	case <-ctx.Done():
		t.Fatal("body did not start")
	}
	select {
	case got := <-result:
		if !errors.Is(got.err, context.Canceled) || !reflect.DeepEqual(got.track, Track{}) {
			t.Fatalf("got %#v", got)
		}
	case <-time.After(time.Second):
		t.Fatal("canceled body did not settle")
	}
}
