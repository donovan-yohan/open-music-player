package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"

	"github.com/openmusicplayer/backend/internal/analyzer"
	"github.com/openmusicplayer/backend/internal/storage"
)

// The object-store seam supplies real encoded bytes under one opaque key. Neither
// filename nor its deliberately wrong object-store metadata describe these bytes.
type timingFixtureStore struct{ audio []byte }

func (s timingFixtureStore) GetObject(_ context.Context, key string) (io.ReadCloser, *storage.ObjectInfo, error) {
	if key != "opaque/object" {
		return nil, nil, fmt.Errorf("unexpected storage key %q", key)
	}
	return io.NopCloser(bytes.NewReader(s.audio)), &storage.ObjectInfo{Size: 1}, nil
}

func TestSourceTimingReceiptHTTP(t *testing.T) {
	if os.Getenv("OMP_TEST_ANALYZER_SOURCE_TIMING") != "1" {
		t.Skip("set OMP_TEST_ANALYZER_SOURCE_TIMING=1 with the analyzer Python dependencies and FFmpeg on PATH")
	}
	for _, tool := range []string{"python3", "ffmpeg"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Fatal(err)
		}
	}
	// 997 native frames at 48 kHz become <513 samples at the Beat This rate.
	// The real helper exercises decode/resample and the existing short-input
	// model bypass; only the checkpoint file's existence is substituted here.
	model := filepath.Join(t.TempDir(), "unused.ckpt")
	if err := os.WriteFile(model, nil, 0600); err != nil {
		t.Fatal(err)
	}
	const rate, frames = 48000, 997
	first := testWAVSamples(rate, frames)
	second := bytes.Clone(first)
	second[44] ^= 0x40 // different decoded first sample, same encoded byte count
	for _, audio := range [][]byte{first, second} {
		result := analyzeTimingFixture(t, audio, model)
		assertExactSourceTiming(t, result, audio, rate, frames)
	}
}

// Full real-model MP3 probe. The expected outcome is explicit because the
// native decoder available to Beat This can differ by runtime.
func TestSourceTimingReceiptGaplessMP3HTTP(t *testing.T) {
	model := os.Getenv("OMP_TEST_ANALYZER_BEAT_MODEL")
	expect := os.Getenv("OMP_TEST_ANALYZER_MP3_RECEIPT")
	if model == "" && expect == "" {
		t.Skip("set OMP_TEST_ANALYZER_BEAT_MODEL and OMP_TEST_ANALYZER_MP3_RECEIPT=match or mismatch")
	}
	if model == "" || (expect != "match" && expect != "mismatch") {
		t.Fatal("require pinned Beat This checkpoint and explicit decoder-match expectation")
	}
	for _, rate := range []int{44100, 48000} {
		t.Run(fmt.Sprint(rate), func(t *testing.T) {
			frames := rate*4 + 137
			encoded := generatedGaplessMP3(t, rate, frames)
			result := analyzeTimingFixture(t, encoded, model)
			var summary, provenance map[string]json.RawMessage
			if err := json.Unmarshal(result.SummaryJSON, &summary); err != nil || summary["waveform"] == nil || summary["duration_sanity"] == nil {
				t.Fatalf("missing ordinary analysis: %s (%v)", result.SummaryJSON, err)
			}
			if expect == "match" {
				assertExactSourceTiming(t, result, encoded, rate, frames)
			} else {
				if err := json.Unmarshal(result.ProvenanceJSON, &provenance); err != nil {
					t.Fatal(err)
				}
				if got, exists := provenance["source_timing_receipt"]; exists {
					t.Fatalf("unmatched PCM produced a receipt: %s", got)
				}
			}
		})
	}
}

func generatedGaplessMP3(t *testing.T, rate, frames int) []byte {
	t.Helper()
	wav := testWAVSamples(rate, frames)[:44]
	binary.LittleEndian.PutUint32(wav[4:], uint32(36+4*frames))
	binary.LittleEndian.PutUint16(wav[22:], 2)
	binary.LittleEndian.PutUint32(wav[28:], uint32(4*rate))
	binary.LittleEndian.PutUint16(wav[32:], 4)
	binary.LittleEndian.PutUint32(wav[40:], uint32(4*frames))
	pcm := make([]byte, 4*frames)
	for i := range frames {
		time := float64(i) / float64(rate)
		kick := math.Sin(2*math.Pi*80*time) * math.Exp(-24*math.Mod(time, .5))
		left := int16(kick * 19000)
		binary.LittleEndian.PutUint16(pcm[4*i:], uint16(left))
		binary.LittleEndian.PutUint16(pcm[4*i+2:], uint16(left/3))
	}
	out := filepath.Join(t.TempDir(), "encoder-output.mp3")
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "ffmpeg", "-hide_banner", "-nostdin", "-loglevel", "error", "-i", "pipe:0", "-codec:a", "libmp3lame", "-q:a", "5", out)
	cmd.Stdin = io.MultiReader(bytes.NewReader(wav), bytes.NewReader(pcm))
	if output, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("encode gapless MP3: %v: %s", err, output)
	}
	encoded, err := os.ReadFile(out)
	if err != nil {
		t.Fatal(err)
	}
	return encoded
}

func TestNativePCMComparisonRefusesEqualLengthShift(t *testing.T) {
	const rate, frames = 44100, 1237
	wav := testWAVSamples(rate, frames)
	path := filepath.Join(t.TempDir(), "opaque-audio")
	if err := os.WriteFile(path, wav, 0600); err != nil {
		t.Fatal(err)
	}
	// Independently reconstruct the expected bytes from PCM16, not FFmpeg
	// output. The wrong variant retains rate, length and original sample values.
	pcm := make([]byte, 4*frames)
	for i := range frames {
		sample := int16(binary.LittleEndian.Uint16(wav[44+2*i:]))
		binary.BigEndian.PutUint32(pcm[4*i:], math.Float32bits(float32(sample)/32768))
	}
	good := sourcePCMFingerprint{RateHz: rate, Channels: 1, Frames: frames, PCMHash: fmt.Sprintf("%x", sha256.Sum256(pcm))}
	shifted := good
	shifted.PCMHash = fmt.Sprintf("%x", sha256.Sum256(append(bytes.Clone(pcm[4:]), pcm[:4]...)))
	shorter := good
	shorter.Frames--
	shorter.PCMHash = fmt.Sprintf("%x", sha256.Sum256(pcm[:len(pcm)-4]))
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if !matchesNativePCM(ctx, path, good) || matchesNativePCM(ctx, path, shifted) || matchesNativePCM(ctx, path, shorter) {
		t.Fatal("native comparison must accept identical PCM, reject a one-frame shift, and observe data beyond a supposedly complete decode")
	}
}

func analyzeTimingFixture(t *testing.T, audio []byte, model string) *analyzer.Result {
	t.Helper()
	client := newTimingFixtureClient(t, timingFixtureStore{audio}, model)
	ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
	defer cancel()
	result, err := client.Analyze(ctx, analyzer.Request{
		TrackID: 42, StorageKey: "opaque/object", DurationMs: 999999,
		ExpectedAnalyzer: analyzerName, ExpectedAnalyzerVersion: analyzerVersion,
	})
	if err != nil {
		t.Fatal(err)
	}
	return result
}

func newTimingFixtureClient(t *testing.T, store analyzerObjectStore, model string) *analyzer.ServiceClient {
	t.Helper()
	server := httptest.NewServer((&analyzerServer{
		storage: store, authToken: "local-test-only", sampleRate: defaultSampleRate,
		waveformHz: defaultWaveformHz, spectral: defaultSpectralConfig(), mirSlots: make(chan struct{}, 1),
		mirHelper: "audio_mir.py", beatModel: model,
	}).routes())
	t.Cleanup(server.Close)
	client, err := analyzer.NewServiceClient(analyzer.ServiceConfig{
		Enabled: true, BaseURL: server.URL, Client: server.Client(), AuthToken: "local-test-only", SourceTimingProof: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	return client
}

func assertExactSourceTiming(t *testing.T, result *analyzer.Result, audio []byte, rate, frames int) {
	t.Helper()
	var provenance map[string]json.RawMessage
	if err := json.Unmarshal(result.ProvenanceJSON, &provenance); err != nil {
		t.Fatal(err)
	}
	var got map[string]any
	raw, ok := provenance["source_timing_receipt"]
	if !ok {
		t.Fatalf("optional exact-source receipt missing from analyzer HTTP result provenance: %s", result.ProvenanceJSON)
	}
	if err := json.Unmarshal(raw, &got); err != nil {
		t.Fatal(err)
	}
	for key, want := range map[string]any{
		"version": float64(1), "source_sha256": fmt.Sprintf("sha256:%x", sha256.Sum256(audio)),
		"encoded_bytes": float64(len(audio)), "source_rate_hz": float64(rate),
		"source_frames": float64(frames), "source_time_origin_frame": float64(0),
	} {
		if got[key] != want {
			t.Fatalf("receipt %s = %v, want %v; full receipt %s", key, got[key], want, raw)
		}
	}
	t.Logf("source receipt %s", raw)
}
