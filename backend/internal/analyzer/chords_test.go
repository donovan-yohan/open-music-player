package analyzer

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
)

func TestAnalyzeChordsClientWire(t *testing.T) {
	const key = "private/fixture/chord.wav"
	digest := "sha256:" + strings.Repeat("a", 64)
	var posts atomic.Int32
	wire := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		posts.Add(1)
		if r.Method != http.MethodPost || r.URL.RequestURI() != "/internal/chords" || r.Header.Get("Authorization") != "Bearer fixture-token" || r.Header.Get("Content-Type") != "application/json" {
			t.Errorf("unexpected chord request method/path/headers: %s %s", r.Method, r.URL.RequestURI())
		}
		body, err := io.ReadAll(r.Body)
		want := fmt.Sprintf(`{"storage_key":%q,"duration_ms":2000,"source_sha256":%q,"source_bytes":1024}`, key, digest)
		if err != nil || string(body) != want {
			t.Errorf("body %q, error %v; want %s", body, err, want)
		}
		fmt.Fprintf(w, `{"analyzer":"chordino","analyzer_version":"1.2.0","duration_ms":2000,"segments":[{"start_ms":0,"end_ms":204,"symbol":"N"},{"start_ms":450,"end_ms":1999,"symbol":"Bbmaj7/D"}],"source_sha256":%q}`, digest)
	}))
	defer wire.Close()
	client := newTestChordClient(t, wire.URL+"/internal/?ignored=yes#ignored", "fixture-token")
	req := ChordRequest{StorageKey: key, DurationMS: 2000, SourceSHA256: digest, SourceBytes: 1024}
	chart, err := client.AnalyzeChords(t.Context(), req)
	want := ChordChart{Analyzer: "chordino", AnalyzerVersion: "1.2.0", DurationMS: 2000, SourceSHA256: digest,
		Segments: []ChordSegment{{StartMS: 0, EndMS: 204, Symbol: "N"}, {StartMS: 450, EndMS: 1999, Symbol: "Bbmaj7/D"}}}
	if err != nil || !reflect.DeepEqual(chart, want) || posts.Load() != 1 {
		t.Fatalf("chart %+v, error %v, posts %d", chart, err, posts.Load())
	}
	for _, state := range []struct {
		client *ServiceClient
		req    ChordRequest
	}{
		{nil, req}, {newTestChordClient(t, wire.URL, ""), req},
		{client, ChordRequest{StorageKey: "https://fixture.invalid/source", DurationMS: 2000}},
	} {
		if _, err := state.client.AnalyzeChords(t.Context(), state.req); err == nil {
			t.Fatal("invalid caller was admitted")
		}
	}
	if posts.Load() != 1 {
		t.Fatal("invalid request reached service")
	}
}

func TestAnalyzeChordsClientRefusesRedirect(t *testing.T) {
	var hits atomic.Int32
	target := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { hits.Add(1) }))
	defer target.Close()
	worker := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, target.URL+"/recipient", http.StatusTemporaryRedirect)
	}))
	defer worker.Close()
	client := newTestChordClient(t, worker.URL, "fixture-token")
	_, err := client.AnalyzeChords(t.Context(), ChordRequest{StorageKey: "private/fixture.wav", DurationMS: 2000})
	if err == nil || hits.Load() != 0 {
		t.Fatalf("redirect not refused: hits %d, error %v", hits.Load(), err)
	}
}

func TestAnalyzeChordsClientBypassesForwardProxy(t *testing.T) {
	var seen, proxied atomic.Int32
	worker := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seen.Add(1)
		w.WriteHeader(http.StatusServiceUnavailable)
	}))
	defer worker.Close()
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		proxied.Add(1)
		w.WriteHeader(http.StatusBadGateway)
	}))
	defer proxy.Close()
	proxyURL, err := url.Parse(proxy.URL)
	if err != nil {
		t.Fatal(err)
	}
	transport := &http.Transport{Proxy: http.ProxyURL(proxyURL)}
	defer transport.CloseIdleConnections()
	client, err := NewServiceClient(ServiceConfig{Enabled: true, BaseURL: worker.URL, AuthToken: "fixture-token", Client: &http.Client{Transport: transport}})
	if err != nil {
		t.Fatal(err)
	}
	_, err = client.AnalyzeChords(t.Context(), ChordRequest{StorageKey: "private/fixture.wav", DurationMS: 2000})
	if !errors.Is(err, ErrChordsUnavailable) || seen.Load() != 1 || proxied.Load() != 0 {
		t.Fatalf("worker requests %d, proxy requests %d, error %v", seen.Load(), proxied.Load(), err)
	}
}

func TestAnalyzeChordsClientRejectsBadResponse(t *testing.T) {
	digest := "sha256:" + strings.Repeat("a", 64)
	valid := fmt.Sprintf(`{"analyzer":"chordino","analyzer_version":"1.2.0","duration_ms":2000,"segments":[{"start_ms":0,"end_ms":2000,"symbol":"C"}],"source_sha256":%q}`, digest)
	for _, tt := range []struct {
		name, response string
		status         int
		wantErr        error
	}{
		{"unknown-fields", strings.Replace(valid, `"symbol":"C"`, `"symbol":"C","confidence":0.7`, 1), 200, nil},
		{"trailing", valid + ` {}`, 200, nil},
		{"no-start-ms", strings.Replace(valid, `"start_ms":0,`, ``, 1), 200, nil},
		{"out-of-range", strings.Replace(valid, `"end_ms":2000`, `"end_ms":2001`, 1), 200, nil},
		{"empty", strings.Replace(valid, `[{"start_ms":0,"end_ms":2000,"symbol":"C"}]`, `[]`, 1), 200, nil},
		{"wrong-digest", strings.Replace(valid, digest, "sha256:"+strings.Repeat("b", 64), 1), 200, ErrChordSourceMismatch},
		{"missing-digest", strings.Replace(valid, digest, "", 1), 200, ErrChordSourceMismatch},
		{"wrong-duration", strings.Replace(valid, `"duration_ms":2000`, `"duration_ms":3001`, 1), 200, ErrChordSourceMismatch},
		{"oversize", valid + strings.Repeat(" ", maxChordResponseBytes), 200, nil},
		{"not-enabled", `{"error":"sensitive storage identifier"}`, 503, ErrChordsUnavailable},
		{"not-deployed", `{"error":"sensitive storage identifier"}`, 404, ErrChordsUnavailable},
		{"source-changed", `{"error":"sensitive storage identifier"}`, 409, ErrChordSourceMismatch},
		{"unsupported", `{"error":"sensitive storage identifier"}`, 422, ErrUnsupported},
	} {
		t.Run(tt.name, func(t *testing.T) {
			wire := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.WriteHeader(tt.status)
				_, _ = io.WriteString(w, tt.response)
			}))
			defer wire.Close()
			client := newTestChordClient(t, wire.URL, "fixture-token")
			got, err := client.AnalyzeChords(t.Context(), ChordRequest{StorageKey: "private/fixture.wav", DurationMS: 2000, SourceSHA256: digest})
			if err == nil || (tt.wantErr != nil && !errors.Is(err, tt.wantErr)) || strings.Contains(err.Error(), "sensitive") || !reflect.DeepEqual(got, ChordChart{}) {
				t.Fatalf("did not refuse safely: got %+v, error %v", got, err)
			}
		})
	}
}

func TestAnalyzeChordsClientHonorsContext(t *testing.T) {
	seen := make(chan struct{})
	wire := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var request ChordRequest
		_ = json.NewDecoder(r.Body).Decode(&request)
		close(seen)
		<-r.Context().Done()
	}))
	defer wire.Close()
	client := newTestChordClient(t, wire.URL, "fixture-token")
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	done := make(chan error, 1)
	go func() {
		_, err := client.AnalyzeChords(ctx, ChordRequest{StorageKey: "fixture.wav", DurationMS: 2000})
		done <- err
	}()
	<-seen
	cancel()
	if err := <-done; !errors.Is(err, context.Canceled) {
		t.Fatalf("got %v; want canceled", err)
	}
}

func newTestChordClient(t *testing.T, baseURL, token string) *ServiceClient {
	t.Helper()
	client, err := NewServiceClient(ServiceConfig{Enabled: true, BaseURL: baseURL, AuthToken: token})
	if err != nil {
		t.Fatal(err)
	}
	return client
}
