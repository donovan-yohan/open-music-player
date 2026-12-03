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

func TestSourceTimingAcrossWorkerClockSkewHTTP(t *testing.T) {
	const callerTimeout = 3400 * time.Millisecond
	for _, tc := range []struct {
		name                                       string
		clockBehind, dispatchHold, ordinaryRelease time.Duration
		wantHash                                   bool
	}{
		{"worker-behind-late-ordinary", 2500 * time.Millisecond, 0, 2500 * time.Millisecond, false},
		{"worker-behind-held-hash", 2500 * time.Millisecond, 200 * time.Millisecond, 1100 * time.Millisecond, true},
		{"worker-ahead-held-hash", -2500 * time.Millisecond, 200 * time.Millisecond, 1100 * time.Millisecond, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			helper, markers := timingDeadlineHelper(t, "slow-hash", true)
			route := timingDeadlineServer(helper)
			dispatched := make(chan time.Time, 1)
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				// Subtracting a worker clock that is behind by d is equivalent to
				// adding d to the absolute wire date. The relative value stays intact.
				ms, err := strconv.ParseInt(r.Header.Get(analyzer.SourceTimingDeadlineHeader), 10, 64)
				if err != nil {
					t.Errorf("missing compatibility deadline: %v", err)
					w.WriteHeader(http.StatusBadRequest)
					return
				}
				r.Header.Set(analyzer.SourceTimingDeadlineHeader, strconv.FormatInt(ms+tc.clockBehind.Milliseconds(), 10))
				time.Sleep(tc.dispatchHold)
				dispatched <- time.Now()
				route.ServeHTTP(w, r)
			}))
			t.Cleanup(server.Close)
			client, err := analyzer.NewServiceClient(analyzer.ServiceConfig{
				Enabled: true, BaseURL: server.URL, Timeout: callerTimeout, SourceTimingProof: true,
			})
			if err != nil {
				t.Fatal(err)
			}
			started := time.Now()
			release := started.Add(tc.ordinaryRelease)
			t.Setenv("TEST_MIR_RELEASE_NS", strconv.FormatInt(release.UnixNano(), 10))
			result, err := client.Analyze(t.Context(), analyzer.Request{TrackID: 42, StorageKey: "opaque/object"})
			finished := time.Now()
			receipt := <-dispatched
			cutoff := receipt.Add(callerTimeout - analyzer.SourceTimingResponseReserve)
			observed, readErr := os.ReadFile(markers)
			t.Logf("ordinary release >= %v; dispatch %v; receipt cutoff %v; result %v; stages %q", release.Sub(started), receipt.Sub(started), cutoff.Sub(started), finished.Sub(started), observed)
			if err != nil {
				t.Fatal(err)
			}
			assertOrdinaryTimingResult(t, result)
			wantStages := "offer\nordinary\n"
			earliest := release
			if tc.wantHash {
				wantStages += "hash\n"
				earliest = cutoff.Add(-10 * time.Millisecond) // wire millisecond flooring and request setup
			}
			if readErr != nil || string(observed) != wantStages {
				t.Fatalf("expected stages %q, got %q (%v)", wantStages, observed, readErr)
			}
			if finished.Before(earliest) || finished.After(earliest.Add(650*time.Millisecond)) || !finished.Before(started.Add(callerTimeout)) {
				t.Fatalf("ordinary reply outside measured window: %v, earliest %v", finished.Sub(started), earliest.Sub(started))
			}
		})
	}
}

func TestSourceTimingDeadlineCompatibilityHTTP(t *testing.T) {
	future := func() string { return fmt.Sprint(time.Now().Add(15 * time.Second).UnixMilli()) }
	past := func() string { return fmt.Sprint(time.Now().Add(-time.Second).UnixMilli()) }
	const ordinary = "ordinary\n"
	const proof = "offer\nordinary\nhash\nnative\n"
	for _, tc := range []struct {
		name       string
		absolute   func() string
		budget     []string
		wantStages string
	}{
		{"old-client", nil, nil, ordinary},
		{"zero", func() string { return "0" }, nil, ordinary},
		{"stale", past, nil, ordinary},
		{"malformed", func() string { return "bad" }, nil, ordinary},
		{"old-helper", future, nil, ordinary},
		{"absolute-only", future, nil, proof},
		{"present-empty-budget", future, []string{""}, ordinary},
		{"malformed-budget", future, []string{"bad"}, ordinary},
		{"duplicate-budget", future, []string{"3000", ""}, ordinary},
		{"valid-budget-with-stale-absolute", past, []string{"3000"}, proof},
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
			if tc.absolute != nil {
				req.Header.Set(analyzer.SourceTimingDeadlineHeader, tc.absolute())
			}
			for _, value := range tc.budget {
				req.Header.Add(analyzer.SourceTimingBudgetHeader, value)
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
			if err != nil || string(observed) != tc.wantStages {
				t.Fatalf("expected stages %q, got %q (%v)", tc.wantStages, observed, err)
			}
		})
	}
}

func TestSourceTimingHelperJSONFramingHTTP(t *testing.T) {
	for _, tc := range []struct {
		name, stages, wantError string
	}{
		{"legacy-pretty", "ordinary\n", ""},
		{"legacy-compact", "ordinary\n", ""},
		{"legacy-trailing", "ordinary\n", "MIR response"},
		{"ordinary-truncated", "offer\nordinary\n", "unexpected EOF"},
		{"ordinary-oversized", "offer\nordinary\n", "byte limit"},
		{"offer-pretty", "offer\nordinary\nhash\nnative\n", ""},
		{"proof-truncated", "offer\nordinary\nhash\n", ""},
		{"proof-malformed", "offer\nordinary\nhash\n", ""},
		{"proof-oversized", "offer\nordinary\nhash\n", ""},
		{"proof-trailing", "offer\nordinary\nhash\n", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			helper, markers := timingDeadlineHelper(t, tc.name, false)
			server := httptest.NewServer(timingDeadlineServer(helper))
			t.Cleanup(server.Close)
			client, err := analyzer.NewServiceClient(analyzer.ServiceConfig{
				Enabled: true, BaseURL: server.URL, Timeout: 6 * time.Second, SourceTimingProof: true,
			})
			if err != nil {
				t.Fatal(err)
			}
			result, err := client.Analyze(t.Context(), analyzer.Request{TrackID: 42, StorageKey: "opaque/object"})
			if tc.wantError != "" {
				if err == nil || !strings.Contains(err.Error(), tc.wantError) {
					t.Fatalf("expected ordinary response error containing %q, got %v", tc.wantError, err)
				}
			} else {
				if err != nil {
					t.Fatal(err)
				}
				assertOrdinaryTimingResult(t, result)
			}
			observed, err := os.ReadFile(markers)
			if err != nil || string(observed) != tc.stages {
				t.Fatalf("expected helper stages %q, got %q (%v)", tc.stages, observed, err)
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
if release := os.environ.get('TEST_MIR_RELEASE_NS'):
    time.sleep(max(0, (int(release) - time.time_ns()) / 1e9))
if os.environ.get('OMP_MIR_SOURCE_TIMING') == '1':
    result['source_pcm'] = fingerprint
if os.environ.get('OMP_MIR_SOURCE_TIMING_OFFER') == '1' and mode != 'old-helper' and not mode.startswith('legacy-'):
    result['source_pcm_offer'] = True
    record('offer')
record('ordinary')
if mode == 'ordinary-truncated':
    print(json.dumps(result)[:-1], flush=True)
    sys.exit(0)
if mode == 'ordinary-oversized':
    result['padding'] = 'x' * (2 << 20)
print(json.dumps(result, indent=2 if mode in ('legacy-pretty', 'offer-pretty') else None), flush=True)
if mode == 'legacy-trailing':
    print('not JSON', flush=True)
if result.get('source_pcm_offer') and sys.stdin.buffer.read(1) == b'1':
    record('hash')
    if mode == 'slow-hash':
        time.sleep(5)
    with open(sys.argv[-1], 'rb') as f:
        encoded = f.read()
    proof = dict(pcm=fingerprint, encoded_sha256=hashlib.sha256(encoded).hexdigest(), encoded_bytes=len(encoded))
    if mode == 'proof-oversized':
        proof['padding'] = 'x' * (2 << 20)
    if mode == 'proof-truncated':
        sys.stdout.write(json.dumps(proof)[:-1])
    elif mode == 'proof-malformed':
        print('{"pcm": false}', flush=True)
    else:
        print(json.dumps(proof, indent=2 if mode == 'offer-pretty' else None), flush=True)
    if mode == 'proof-trailing':
        print('not JSON', flush=True)
`), 0600); err != nil {
		t.Fatal(err)
	}
	return helper, markers
}
