package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/openmusicplayer/backend/internal/analyzer"
)

// The real route, service client, subprocess transport and ordinary waveform
// decoder run over loopback. The MIR fixture withholds ordinary output until
// near the real HTTP timeout; the native-proof subprocess would run past it.
func TestSourceTimingDoesNotStrandOrdinaryHTTPResult(t *testing.T) {
	const callerTimeout = 3 * time.Second
	helper, markers := timingDeadlineHelper(t, "near", true)
	server := httptest.NewServer(timingDeadlineServer(helper))
	t.Cleanup(server.Close)
	client, err := analyzer.NewServiceClient(analyzer.ServiceConfig{
		Enabled: true, BaseURL: server.URL, Client: &http.Client{Timeout: callerTimeout}, SourceTimingProof: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	started := time.Now()
	t.Setenv("TEST_MIR_RELEASE_NS", fmt.Sprint(started.Add(callerTimeout-500*time.Millisecond).UnixNano()))
	result, err := client.Analyze(context.Background(), analyzer.Request{TrackID: 42, StorageKey: "opaque/object"})
	if err != nil {
		observed, _ := os.ReadFile(markers)
		t.Fatalf("ordinary HTTP result stranded after %v: %v; stages: %s", time.Since(started), err, observed)
	}
	assertOrdinaryTimingResult(t, result)
	observed, err := os.ReadFile(markers)
	if err != nil || string(observed) != "offer\nordinary\n" {
		t.Fatalf("expected ordinary MIR to finish without entering proof, stages: %q (%v)", observed, err)
	}
	t.Logf("ordinary response received after %v (caller timeout %v); stages: %q", time.Since(started), callerTimeout, observed)
}

func TestSourceTimingTimeoutStillReturnsOrdinaryHTTPResult(t *testing.T) {
	for _, tc := range []struct {
		mode         string
		stages       string
		contextFirst bool
	}{
		{"slow-hash", "offer\nordinary\nhash\n", false},
		{"slow-native", "offer\nordinary\nhash\nnative\n", true},
	} {
		t.Run(tc.mode, func(t *testing.T) {
			const callerTimeout = 3400 * time.Millisecond
			helper, markers := timingDeadlineHelper(t, tc.mode, true)
			received := make(chan string, 1)
			route := timingDeadlineServer(helper)
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				received <- r.Header.Get(analyzer.SourceTimingDeadlineHeader)
				route.ServeHTTP(w, r)
			}))
			t.Cleanup(server.Close)
			ctx := context.Background()
			started := time.Now()
			deadline := started.Add(callerTimeout)
			timeout := callerTimeout
			if tc.contextFirst {
				var cancel context.CancelFunc
				ctx, cancel = context.WithDeadline(ctx, deadline)
				defer cancel()
				timeout = 15 * time.Second
			}
			client, err := analyzer.NewServiceClient(analyzer.ServiceConfig{
				Enabled: true, BaseURL: server.URL, Client: &http.Client{Timeout: timeout}, SourceTimingProof: true,
			})
			if err != nil {
				t.Fatal(err)
			}
			result, err := client.Analyze(ctx, analyzer.Request{TrackID: 42, StorageKey: "opaque/object"})
			finished := time.Now()
			if err != nil {
				t.Fatal(err)
			}
			assertOrdinaryTimingResult(t, result)
			wireMS, err := strconv.ParseInt(<-received, 10, 64)
			if err != nil {
				t.Fatal(err)
			}
			wireCutoff := time.UnixMilli(wireMS)
			if delta := wireCutoff.Sub(deadline.Add(-analyzer.SourceTimingResponseReserve)); delta < -time.Millisecond || delta > 200*time.Millisecond {
				t.Fatalf("proof cutoff %v not based on earlier deadline %v: delta %v", wireCutoff, deadline, delta)
			}
			if finished.Before(wireCutoff) || finished.After(wireCutoff.Add(time.Second)) || !finished.Before(deadline) {
				t.Fatalf("reply did not leave the ordinary-response reserve: reply=%v cutoff=%v deadline=%v", finished, wireCutoff, deadline)
			}
			observed, err := os.ReadFile(markers)
			if err != nil || string(observed) != tc.stages {
				t.Fatalf("expected stages %q, got %q (%v)", tc.stages, observed, err)
			}
			t.Logf("ordinary response after %v; proof cutoff after %v; stages %q", finished.Sub(started), wireCutoff.Sub(started), observed)
		})
	}
}

func TestSourceTimingDeadlineCompatibilityHTTP(t *testing.T) {
	for _, tc := range []struct {
		name   string
		header func() string
	}{
		{"old-client", func() string { return "" }},
		{"zero", func() string { return "0" }},
		{"stale", func() string { return fmt.Sprint(time.Now().Add(-time.Second).UnixMilli()) }},
		{"malformed", func() string { return "bad" }},
		{"old-helper", func() string { return fmt.Sprint(time.Now().Add(15 * time.Second).UnixMilli()) }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			// An inherited old capability must not opt even a legacy helper in.
			t.Setenv("OMP_MIR_SOURCE_TIMING", "1")
			helper, markers := timingDeadlineHelper(t, tc.name, false)
			server := httptest.NewServer(timingDeadlineServer(helper))
			t.Cleanup(server.Close)
			req, err := http.NewRequestWithContext(t.Context(), http.MethodPost, server.URL+"/analyze", strings.NewReader(`{"storage_key":"opaque/object"}`))
			if err != nil {
				t.Fatal(err)
			}
			if cutoff := tc.header(); cutoff != "" {
				req.Header.Set(analyzer.SourceTimingDeadlineHeader, cutoff)
			}
			resp, err := (&http.Client{Timeout: 5 * time.Second}).Do(req)
			if err != nil {
				t.Fatal(err)
			}
			defer resp.Body.Close()
			if resp.StatusCode != http.StatusOK {
				t.Fatalf("ordinary response status = %d", resp.StatusCode)
			}
			var response struct {
				Summary    json.RawMessage `json:"summary"`
				Provenance json.RawMessage `json:"provenance"`
			}
			if err := json.NewDecoder(resp.Body).Decode(&response); err != nil {
				t.Fatal(err)
			}
			assertOrdinaryTimingResult(t, &analyzer.Result{SummaryJSON: response.Summary, ProvenanceJSON: response.Provenance})
			observed, err := os.ReadFile(markers)
			if err != nil || string(observed) != "ordinary\n" {
				t.Fatalf("unexpected proof stage: %q (%v)", observed, err)
			}
		})
	}
}

func timingDeadlineServer(helper string) http.Handler {
	return (&analyzerServer{
		storage: timingFixtureStore{testWAVSamples(48000, 997)}, sampleRate: defaultSampleRate,
		waveformHz: defaultWaveformHz, spectral: defaultSpectralConfig(), mirSlots: make(chan struct{}, 1),
		mirHelper: helper, beatModel: "unused",
	}).routes()
}

func assertOrdinaryTimingResult(t *testing.T, result *analyzer.Result) {
	t.Helper()
	var summary, provenance map[string]json.RawMessage
	if err := json.Unmarshal(result.SummaryJSON, &summary); err != nil || summary["waveform"] == nil || summary["duration_sanity"] == nil {
		t.Fatalf("missing ordinary analysis: %s (%v)", result.SummaryJSON, err)
	}
	if err := json.Unmarshal(result.ProvenanceJSON, &provenance); err != nil || provenance["source_timing_receipt"] != nil {
		t.Fatalf("expected ordinary provenance with no receipt: %s (%v)", result.ProvenanceJSON, err)
	}
}

func timingDeadlineHelper(t *testing.T, mode string, slowFFmpeg bool) (helper, markers string) {
	t.Helper()
	ffmpeg, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := exec.LookPath("python3"); err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	helper, markers = filepath.Join(dir, "mir.py"), filepath.Join(dir, "stages")
	t.Setenv("TEST_MIR_STAGES", markers)
	t.Setenv("TEST_MIR_MODE", mode)
	t.Setenv("TEST_MIR_REAL_FFMPEG", ffmpeg)
	if slowFFmpeg {
		t.Setenv("TEST_MIR_SLOW_FFMPEG", "1")
	} else {
		t.Setenv("TEST_MIR_SLOW_FFMPEG", "0")
	}
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
	if err := os.WriteFile(filepath.Join(dir, "ffmpeg"), []byte(`#!/bin/sh
for arg do
    if [ "$arg" = pcm_f32be ]; then
        printf 'native\n' >> "$TEST_MIR_STAGES"
        if [ "$TEST_MIR_SLOW_FFMPEG" = 1 ]; then exec /bin/sleep 5; fi
    fi
done
exec "$TEST_MIR_REAL_FFMPEG" "$@"
`), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(helper, []byte(`import hashlib, json, os, sys, time

def record(stage):
    with open(os.environ['TEST_MIR_STAGES'], 'a') as f:
        f.write(stage + '\n')

mode = os.environ['TEST_MIR_MODE']
frames = int(sys.argv[sys.argv.index('--waveform-frames') + 1])
result = dict(spectral_bands={k: [0.2] * frames for k in ('low', 'mid', 'high')},
    spectral_normalization=1, spectral_provenance='librosa-mel-bands-v2', spectral_channel_set='bands3-v1')
fingerprint = dict(rate_hz=48000, channels=1, frames=997, sha256='0'*64)
if mode == 'near':
    time.sleep(max(0, (int(os.environ['TEST_MIR_RELEASE_NS']) - time.time_ns()) / 1e9))
if os.environ.get('OMP_MIR_SOURCE_TIMING') == '1':
    result['source_pcm'] = fingerprint
if os.environ.get('OMP_MIR_SOURCE_TIMING_OFFER') == '1' and mode != 'old-helper':
    result['source_pcm_offer'] = True
    record('offer')
record('ordinary')
print(json.dumps(result), flush=True)
if result.get('source_pcm_offer') and sys.stdin.buffer.read(1) == b'1':
    record('hash')
    if mode == 'slow-hash':
        time.sleep(5)
    with open(sys.argv[-1], 'rb') as f:
        encoded = f.read()
    print(json.dumps(dict(pcm=fingerprint, encoded_sha256=hashlib.sha256(encoded).hexdigest(),
        encoded_bytes=len(encoded))), flush=True)
`), 0600); err != nil {
		t.Fatal(err)
	}
	return helper, markers
}
