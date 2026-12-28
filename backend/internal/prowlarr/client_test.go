package prowlarr

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"net/http/httptrace"
	"net/url"
	"reflect"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const syntheticKey = "fixture-credential-12345678"

func settings(base string) map[string]string {
	return map[string]string{
		"PROWLARR_ENABLED":     "true",
		"PROWLARR_URL":         base,
		"PROWLARR_API_KEY":     syntheticKey,
		"PROWLARR_INDEXER_IDS": "7, 21",
	}
}

func fromSettings(values map[string]string) (*Client, error) {
	return NewFromEnv(func(name string) string { return values[name] })
}

func fixtureClient(t *testing.T, base string) *Client {
	t.Helper()
	client, err := fromSettings(settings(base))
	if err != nil || client == nil {
		t.Fatalf("configure fixture: %v", err)
	}
	return client
}

func TestOffersSearchesOnlyTheSelectedAlbumAndReturnsMetadata(t *testing.T) {
	var calls, traceHeaders atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		want := url.Values{
			"query": {"Áster & Bee No Signal"}, "type": {"search"}, "indexerIds": {"7", "21"},
			"categories": {"3000"}, "limit": {"50"}, "offset": {"0"},
		}
		if r.Method != http.MethodGet || r.URL.Path != "/prefix/api/v1/search" || !reflect.DeepEqual(r.URL.Query(), want) || r.ContentLength != 0 {
			t.Error("expected a single scoped keyword search, not a grab or an unscoped search")
		}
		if !slices.Equal(r.Header.Values("X-Api-Key"), []string{syntheticKey}) || r.Header.Get("Accept") != "application/json" || r.Header.Get("Authorization") != "" || r.Header.Get("Cookie") != "" {
			t.Error("unexpected authorization or content negotiation")
		}
		w.Header().Set("Content-Type", "application/json")
		io.WriteString(w, `[
			{"indexerId":7,"indexer":"First","title":"Aster & Bee - No Signal (2024) [FLAC]","size":4200000000,"categories":[{"id":3040}],"guid":"sensitive-guid","downloadUrl":"https://private.invalid/api?key=`+syntheticKey+`","infoUrl":"https://private.invalid/info","magnetUrl":"magnet:?xt=fixture","infoHash":"hidden"},
			{"indexerId":7,"indexer":"First","title":"Aster & Bee - No Signal (2024) [FLAC]","size":4200000000,"categories":[{"id":3000}]},
			{"indexerId":21,"indexer":"Second","title":"Áster & Bee 2024 No Signal MP3","size":400,"categories":[{"id":3010}]},
			{"indexerId":999,"indexer":"Not approved","title":"Aster & Bee - No Signal","size":123,"categories":[{"id":3000}]},
			{"indexerId":7,"indexer":"Not audio","title":"Aster & Bee - No Signal","size":123,"categories":[{"id":5000}]},
			{"indexerId":7,"indexer":"No category","title":"Aster & Bee - No Signal","size":123},
			{"indexerId":7,"indexer":"Near miss","title":"Aster & Bee - No Signals","size":123,"categories":[{"id":3000}]},
			{"indexerId":7,"indexer":"Sequel","title":"Aster & Bee - No Signal 2","size":123,"categories":[{"id":3000}]},
			{"indexerId":7,"indexer":"Wrong artist","title":"Other Artist - No Signal","size":123,"categories":[{"id":3000}]}
		]`)
	}))
	defer server.Close()
	client := fixtureClient(t, server.URL+"/prefix/")
	if calls.Load() != 0 {
		t.Fatal("construction contacted the provider")
	}
	ctx := httptrace.WithClientTrace(t.Context(), &httptrace.ClientTrace{WroteHeaderField: func(string, []string) { traceHeaders.Add(1) }})
	got, partial, err := client.Offers(ctx, "Áster & Bee", "No Signal")
	if err != nil || partial || calls.Load() != 1 || traceHeaders.Load() != 0 {
		t.Fatalf("search: err=%v partial=%v calls=%d trace=%d", err, partial, calls.Load(), traceHeaders.Load())
	}
	wire, err := json.Marshal(got)
	if err != nil || string(wire) != `[{"title":"Aster \u0026 Bee - No Signal (2024) [FLAC]","indexer":"First","sizeBytes":4200000000},{"title":"Áster \u0026 Bee 2024 No Signal MP3","indexer":"Second","sizeBytes":400}]` {
		t.Fatal("wrong metadata or leaked upstream fields")
	}
}

func TestOffersRejectsUnusableSelectionsBeforeDispatch(t *testing.T) {
	var calls atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		io.WriteString(w, `[]`)
	}))
	defer server.Close()
	client := fixtureClient(t, server.URL)
	for _, name := range []string{"", " ", "*", "\x00", "test\nartist", "https://fixture.invalid/album", "magnet:?xt=synthetic", "token=fixture", syntheticKey, strings.Repeat("界", 257)} {
		for _, args := range [][2]string{{name, "Album"}, {"Artist", name}} {
			got, _, err := client.Offers(t.Context(), args[0], args[1])
			if err == nil || len(got) != 0 || calls.Load() != 0 || strings.Contains(err.Error(), syntheticKey) {
				t.Fatal("unsafe selection sent or reflected")
			}
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, _, err := client.Offers(ctx, "Artist", "Album"); err != context.Canceled || calls.Load() != 0 {
		t.Fatal("canceled request dispatched or lost cancellation")
	}
	got, partial, err := client.Offers(t.Context(), "Artist", "Album")
	if err != nil || partial || got == nil || len(got) != 0 || calls.Load() != 1 {
		t.Fatalf("valid empty result: %v partial=%v calls=%d", err, partial, calls.Load())
	}
}

func TestOffersNeverExposesUnsafeDisplayFields(t *testing.T) {
	var rows []map[string]any
	add := func(title, indexer string, size int64) {
		rows = append(rows, map[string]any{"indexerId": 7, "indexer": indexer, "title": title, "size": size, "categories": []map[string]int{{"id": 3000}}})
	}
	const title = "Artist - Album FLAC"
	add(title, "First", 500)
	for _, value := range []string{
		syntheticKey, strings.ToUpper(syntheticKey), "API Key: hidden", "passkey=hidden", "Bearer sensitive", "magnet:?xt=urn:btih:hidden",
		"https://indexer.invalid/path", "//example.invalid/path", "www.private.org", "user@private.org", "private.example/download/9", "127.0.0.1:9696",
		"https%3A%2F%2Fhost", "file:///private", "<html>", "Unsafe\nlabel", "unsafe\u202elabel", strings.Repeat("x", 600),
	} {
		add(title+" "+value, "First", 51)
		add(title, value, 52)
	}
	add(title, "First", -100)
	add(title, "", 400)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		if err := json.NewEncoder(w).Encode(rows); err != nil {
			t.Error(err)
		}
	}))
	defer server.Close()
	got, partial, err := fixtureClient(t, server.URL).Offers(t.Context(), "Artist", "Album")
	if err != nil || !partial || !slices.Equal(got, []Offer{{Title: title, Indexer: "First", SizeBytes: 500}}) {
		t.Fatalf("unsafe rows not isolated: %d offers, partial=%v, err=%v", len(got), partial, err)
	}
}

func TestOffersBoundsAndDoesNotFollowOrReflectResponses(t *testing.T) {
	var logs bytes.Buffer
	defer log.SetOutput(log.Writer())
	log.SetOutput(&logs)
	defer func() {
		if strings.Contains(logs.String(), syntheticKey) || strings.Contains(logs.String(), "private.invalid") {
			t.Error("upstream details reached logs")
		}
	}()
	var followed atomic.Int32
	sink := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { followed.Add(1) }))
	defer sink.Close()
	for _, tc := range []struct {
		name           string
		status         int
		location, body string
	}{
		{"same origin redirect", 302, "/api/v1/search?grab=" + syntheticKey, ""},
		{"cross origin redirect", 307, sink.URL + "/grab", ""},
		{"malformed redirect", 301, "://" + syntheticKey, ""},
		{"authentication failed", 401, "", "https://private.invalid/" + syntheticKey},
		{"throttled", 429, "", syntheticKey},
		{"server failure", 503, "", "internal error: " + syntheticKey},
		{"unexpected object", 200, "", `{"url":"https://private.invalid/"}`},
		{"invalid JSON", 200, "", "[" + syntheticKey},
		{"null array", 200, "", "null"},
		{"trailing data", 200, "", `[] []`},
		{"oversized chunked body", 200, "", "[]" + strings.Repeat(" ", 1<<20)},
		{"too many rows", 200, "", "[" + strings.Repeat("{},", 50) + "{}]"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var calls atomic.Int32
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if calls.Add(1) != 1 {
					w.WriteHeader(http.StatusBadRequest)
					return
				}
				if tc.location != "" {
					w.Header().Set("Location", tc.location)
				}
				w.WriteHeader(tc.status)
				w.(http.Flusher).Flush()
				io.WriteString(w, tc.body)
			}))
			defer server.Close()
			got, partial, err := fixtureClient(t, server.URL).Offers(t.Context(), "Artist", "Album")
			if err == nil || got != nil || !partial || calls.Load() != 1 || followed.Load() != 0 {
				t.Fatal("unexpected success, retry or redirect")
			}
			for _, secret := range []string{syntheticKey, "private.invalid", server.URL, "Artist", "Album", "http:"} {
				if strings.Contains(err.Error(), secret) {
					t.Error("provider error reflected sensitive data")
				}
			}
		})
	}
}

func TestOffersPrivateTransportDoesNotExposeCredentialsToDiagnostics(t *testing.T) {
	var calls atomic.Int32
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		if r.ProtoMajor != 1 || r.Header.Get("X-Api-Key") != syntheticKey {
			t.Error("expected a private HTTP/1 request with a credential header")
		}
		if r.URL.Query().Get("query") == "Broken Album" {
			conn, rw, err := w.(http.Hijacker).Hijack()
			if err != nil {
				t.Error(err)
				return
			}
			defer conn.Close()
			io.WriteString(rw, "HTTP/1.1 200 OK\r\nInvalid Header: "+syntheticKey+"\r\n\r\n")
			rw.Flush()
			return
		}
		io.WriteString(w, `[]`)
	}))
	server.EnableHTTP2 = true
	server.StartTLS()
	defer server.Close()
	for _, artist := range []string{"Healthy", "Broken"} {
		client := fixtureClient(t, server.URL)
		client.transport.TLSClientConfig = server.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
		got, partial, err := client.Offers(t.Context(), artist, "Album")
		if artist == "Healthy" && (err != nil || partial || len(got) != 0) {
			t.Fatalf("valid TLS request failed: %v", err)
		}
		if artist == "Broken" && (err == nil || !partial || strings.Contains(err.Error(), syntheticKey) || strings.Contains(err.Error(), server.URL)) {
			t.Error("reflected transport failure not isolated")
		}
	}
	if calls.Load() != 2 {
		t.Fatalf("wrong number of provider requests: %d", calls.Load())
	}
}

func TestOffersSharesBudgetAndHonorsUpstreamBackoff(t *testing.T) {
	for _, tc := range []struct {
		name       string
		status     int
		retryAfter string
		wantCalls  int32
	}{
		{"ready after cooldown", 200, "", 2},
		{"rate limited", 429, "", 1},
		{"busy with delay", 503, "30", 1},
		{"overflowing hold", 429, strings.Repeat("9", 80), 1},
		{"busy with date", 503, time.Now().UTC().Add(time.Minute).Format(http.TimeFormat), 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			var calls atomic.Int32
			started, release := make(chan struct{}), make(chan struct{})
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if calls.Add(1) == 1 {
					close(started)
					select {
					case <-r.Context().Done():
						return
					case <-release:
					}
					w.Header().Set("Retry-After", tc.retryAfter)
					w.WriteHeader(tc.status)
				}
				io.WriteString(w, `[]`)
			}))
			defer server.Close()
			client := fixtureClient(t, server.URL)
			ctx, cancel := context.WithTimeout(t.Context(), 4*time.Second)
			defer cancel()
			done := make(chan error, 1)
			go func() {
				_, _, err := client.Offers(ctx, "Artist", "Album")
				done <- err
			}()
			select {
			case <-started:
			case <-ctx.Done():
				t.Fatal("no initial dispatch")
			}
			if _, partial, err := client.Offers(ctx, "Another", "Selection"); err == nil || !partial || calls.Load() != 1 {
				t.Error("concurrent request admitted")
			}
			close(release)
			if err := <-done; (err == nil) != (tc.status == 200) {
				t.Fatalf("initial status %d: %v", tc.status, err)
			}
			if _, _, err := client.Offers(ctx, "Another", "Selection"); err == nil || calls.Load() != 1 {
				t.Fatal("immediate repeat admitted")
			}
			select {
			case <-time.After(time.Second):
			case <-ctx.Done():
				t.Fatal("budget expired before cooldown")
			}
			_, _, err := client.Offers(ctx, "Another", "Selection")
			if calls.Load() != tc.wantCalls || (err == nil) != (tc.wantCalls == 2) {
				t.Errorf("after cooldown: calls=%d err=%v", calls.Load(), err)
			}
		})
	}
}

func TestOffersCancelsStalledBodyAndBoundsItsOwnDeadline(t *testing.T) {
	for _, test := range []string{"cancel", "default timeout"} {
		t.Run(test, func(t *testing.T) {
			t.Parallel()
			started, stopped := make(chan struct{}), make(chan struct{})
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				io.WriteString(w, `[]`)
				w.(http.Flusher).Flush()
				close(started)
				<-r.Context().Done()
				close(stopped)
			}))
			defer server.Close()
			client := fixtureClient(t, server.URL)
			ctx, cancel := context.WithTimeout(t.Context(), 9*time.Second)
			defer cancel()
			done := make(chan error, 1)
			go func() {
				got, partial, err := client.Offers(ctx, "Artist", "Album")
				if got != nil || !partial {
					t.Error("accepted unfinished response")
				}
				done <- err
			}()
			select {
			case <-started:
			case <-ctx.Done():
				t.Fatal("no request")
			}
			want := context.DeadlineExceeded
			if test == "cancel" {
				want = context.Canceled
				cancel()
			}
			if err := <-done; err != want || test == "default timeout" && ctx.Err() != nil {
				t.Fatalf("stalled response: got %v, want %v before the outer deadline", err, want)
			}
			select {
			case <-stopped:
			case <-time.After(time.Second):
				t.Fatal("provider request remained active")
			}
		})
	}
}

func TestExplicitOptInAndIndexerAllowlist(t *testing.T) {
	for _, flag := range []string{"", "0", "false"} {
		client, err := NewFromEnv(func(name string) string {
			if name != "PROWLARR_ENABLED" {
				t.Fatalf("read %s while disabled", name)
			}
			return flag
		})
		if client != nil || err != nil {
			t.Fatalf("disabled flag %q: %v %v", flag, client, err)
		}
	}
	for _, base := range []string{"http://127.0.0.1:9696", "http://[::1]:9696", "https://service.invalid/arr/"} {
		client, err := fromSettings(settings(base))
		if client == nil || err != nil {
			t.Errorf("valid config: %v", err)
		} else if text := fmt.Sprintf("%v %+v %#v", client, client, client); strings.Contains(text, syntheticKey) || strings.Contains(text, base) {
			t.Error("formatted client leaked configuration")
		}
	}
	for name, bad := range map[string][]string{
		"PROWLARR_ENABLED":     {"yes-please"},
		"PROWLARR_URL":         {"", "//service.invalid", "file:///tmp", "http://service.invalid", "https://user@service.invalid", "https://service.invalid/?key=" + syntheticKey, "https://service.invalid/#", "https://service.invalid:0", "https://service.invalid:65536", "https://service.invalid/../other", "https://service.invalid/%2e%2e", "https:///missing"},
		"PROWLARR_API_KEY":     {"", " ", "header\ninjection", strings.Repeat("k", 257)},
		"PROWLARR_INDEXER_IDS": {"", "  ", "*", "0", "-1", "+1", "01", "1,0", "7,7", "1,", "1,,3", "7,abc", "2147483648", "1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17"},
	} {
		for _, input := range bad {
			values := settings("https://service.invalid")
			values[name] = input
			client, err := fromSettings(values)
			if client != nil || err == nil || strings.Contains(err.Error(), syntheticKey) || strings.Contains(err.Error(), "service.invalid") {
				t.Errorf("unsafe or accepted invalid %s configuration", name)
			}
		}
	}
}
