package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/openmusicplayer/backend/internal/analyzer"
	"github.com/openmusicplayer/backend/internal/storage"
)

const fixtureChordToken = "fixture-service-token"
const fixtureChordKey = "tracks/chord-fixture.wav"
const fixtureChordDiagnostic = "secret fixture storage diagnostic"

func TestChordRuntimeRejectsWrappersBeforeExecuting(t *testing.T) {
	dir := t.TempDir()
	marker := filepath.Join(dir, "wrapper-started")
	code := fmt.Sprintf("#!/bin/sh\n: > '%s'\nprintf 'chordino 1.2.0'\n", strings.ReplaceAll(marker, "'", "'\\''"))
	for _, tool := range []string{"chordino", "ffmpeg"} {
		if err := os.WriteFile(filepath.Join(dir, tool), []byte(code), 0700); err != nil {
			t.Fatal(err)
		}
	}
	// Ensure startup sees exactly the fixture path for FFmpeg. The real local
	// tools are tested separately through the authenticated synthetic smoke.
	t.Setenv("PATH", dir)
	if worker, err := loadChordRuntime(t.Context(), filepath.Join(dir, "chordino"), "1.2.0", fixtureChordToken); worker != nil || err == nil || !strings.Contains(err.Error(), "Chordino must be") {
		t.Fatalf("unexpected Chordino wrapper admission: %v", err)
	}
	native, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	if worker, err := loadChordRuntime(t.Context(), native, "1.2.0", fixtureChordToken); worker != nil || err == nil || !strings.Contains(err.Error(), "FFmpeg executable") {
		t.Fatalf("unexpected FFmpeg wrapper admission: %v", err)
	}
	if _, err := os.Stat(marker); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("wrapper ran or marker could not be checked: %v", err)
	}
}

func TestChordRouteRequiresInternalBearer(t *testing.T) {
	for _, tt := range []struct {
		name, method, serviceToken, authorization string
		want                                      int
	}{
		{"missing", http.MethodPost, fixtureChordToken, "", http.StatusUnauthorized},
		{"wrong", http.MethodPost, fixtureChordToken, "Bearer wrong", http.StatusUnauthorized},
		{"no-service-token", http.MethodPost, "", "", http.StatusUnauthorized},
		{"disabled", http.MethodPost, fixtureChordToken, "Bearer " + fixtureChordToken, http.StatusServiceUnavailable},
		{"get", http.MethodGet, fixtureChordToken, "Bearer " + fixtureChordToken, http.StatusMethodNotAllowed},
	} {
		t.Run(tt.name, func(t *testing.T) {
			wire := startChordHTTP(t, &analyzerServer{authToken: tt.serviceToken})
			assertChordHTTP(t, wire, tt.method, tt.authorization, `{}`, tt.want)
		})
	}
}

func TestChordHTTPWithFixtureWorker(t *testing.T) {
	t.Setenv("ANALYZER_AUTH_TOKEN", fixtureChordToken)
	source := testWAV(8000, 2)
	req := chordFixtureRequest(source, 2000)
	worker := fixtureChordWorker(t, fixtureChordFFmpeg(t), `printf '0.000000	0.125000	N\n0.125000	1.110000	C/E\n1.200000	2.000000	Am\n'`)
	var fetches atomic.Int32
	store := chordStoreFunc(func(_ context.Context, key string) (io.ReadCloser, *storage.ObjectInfo, error) {
		fetches.Add(1)
		if key != req.StorageKey {
			return nil, nil, errors.New("wrong fixture key")
		}
		return io.NopCloser(bytes.NewReader(source)), &storage.ObjectInfo{Size: int64(len(source))}, nil
	})
	wire := startChordHTTP(t, &analyzerServer{storage: store, authToken: fixtureChordToken, chords: worker})
	client := chordFixtureClient(t, wire)
	chart, err := client.AnalyzeChords(t.Context(), req)
	if err != nil {
		t.Fatal(err)
	}
	want := analyzer.ChordChart{Analyzer: "chordino", AnalyzerVersion: "1.2.0", DurationMS: 2000, SourceSHA256: req.SourceSHA256,
		Segments: []analyzer.ChordSegment{{StartMS: 0, EndMS: 125, Symbol: "N"}, {StartMS: 125, EndMS: 1110, Symbol: "C/E"}, {StartMS: 1200, EndMS: 2000, Symbol: "Am"}}}
	if !reflect.DeepEqual(chart, want) || fetches.Load() != 1 {
		t.Fatalf("chart %+v, reads %d; want %+v and one read", chart, fetches.Load(), want)
	}
	// The readback digest reflects bytes read even if the caller has no digest/size.
	withoutProof := analyzer.ChordRequest{StorageKey: req.StorageKey, DurationMS: 2500}
	chart, err = client.AnalyzeChords(t.Context(), withoutProof)
	if err != nil || !reflect.DeepEqual(chart, want) || fetches.Load() != 2 {
		t.Fatalf("unknown-proof chart %+v, reads %d, error %v; want decoded duration and real digest", chart, fetches.Load(), err)
	}
}

func TestChordHTTPPassesCanonicalWAVWithoutFFmpeg(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("PATH", dir)
	source := progressionChordWAV(chordSampleRate)
	worker := fixtureChordWorker(t, filepath.Join(dir, "must-not-launch-ffmpeg"), `printf '0.000000	16.000000	C\n'`)
	wire := startChordHTTP(t, &analyzerServer{authToken: fixtureChordToken, chords: worker, storage: chordFixtureStore(source, 0)})
	chart, err := chordFixtureClient(t, wire).AnalyzeChords(t.Context(), chordFixtureRequest(source, 16000))
	if err != nil || chart.DurationMS != 16000 {
		t.Fatalf("canonical PCM should not need FFmpeg: chart %+v, error %v", chart, err)
	}
}

func TestChordHTTPRejectsInputsBeforeStore(t *testing.T) {
	var fetches atomic.Int32
	wire := startChordHTTP(t, &analyzerServer{authToken: fixtureChordToken, chords: &chordRuntime{slot: make(chan struct{}, 1)}, storage: chordStoreFunc(func(context.Context, string) (io.ReadCloser, *storage.ObjectInfo, error) {
		fetches.Add(1)
		return nil, nil, errors.New("not admitted")
	})})
	for _, tt := range []struct {
		name, body string
		status     int
	}{
		{"size", strings.Repeat(" ", chordRequestLimit) + `{}`, 413},
		{"trailing", `{"storage_key":"fixture.wav","duration_ms":2000} {}`, 400},
		{"unknown-source-url", `{"storage_key":"fixture.wav","duration_ms":2000,"source_url":"https://fixture.invalid"}`, 400},
		{"alias", `{"Storage_Key":"fixture.wav","duration_ms":2000}`, 400},
		{"duplicate", `{"storage_key":"fixture.wav","duration_ms":1,"duration_ms":2000}`, 400},
		{"null", `{"storage_key":"fixture.wav","duration_ms":2000,"source_bytes":null}`, 400},
		{"wrong-type", `{"storage_key":"fixture.wav","duration_ms":2.0}`, 400},
		{"key-is-url", `{"storage_key":"https://fixture.invalid/secret.wav","duration_ms":2000}`, 422},
		{"traversal", `{"storage_key":"tracks/../secret.wav","duration_ms":2000}`, 422},
		{"empty-key", `{"storage_key":"","duration_ms":2000}`, 422},
		{"duration-missing", `{"storage_key":"fixture.wav"}`, 422},
		{"duration-max", `{"storage_key":"fixture.wav","duration_ms":900001}`, 422},
		{"hash-uppercase", `{"storage_key":"fixture.wav","duration_ms":2000,"source_sha256":"sha256:` + strings.Repeat("A", 64) + `"}`, 422},
		{"bytes-negative", `{"storage_key":"fixture.wav","duration_ms":2000,"source_bytes":-1}`, 422},
		{"bytes-max", `{"storage_key":"fixture.wav","duration_ms":2000,"source_bytes":268435457}`, 422},
	} {
		t.Run(tt.name, func(t *testing.T) {
			assertChordHTTP(t, wire, http.MethodPost, "Bearer "+fixtureChordToken, tt.body, tt.status)
		})
	}
	if fetches.Load() != 0 {
		t.Fatal("invalid input reached storage")
	}
}

func TestChordHTTPRejectsStaleOrUnreadableSource(t *testing.T) {
	source := testWAV(chordSampleRate, 2)
	good := chordFixtureRequest(source, 2000)
	other := append([]byte(nil), source...)
	other[len(other)-1] ^= 1
	for _, tt := range []struct {
		name   string
		req    analyzer.ChordRequest
		store  chordStoreFunc
		status int
	}{
		{"same-size-different-bytes", good, chordFixtureStore(other, int64(len(source))), 409},
		{"extra-byte-after-exact-prefix", good, chordFixtureStore(append(source[:len(source):len(source)], 0), 0), 409},
		{"short-body-with-exact-stat", good, chordFixtureStore(source[:len(source)-1], int64(len(source))), 409},
		{"partial-body-then-read-error", good, func(context.Context, string) (io.ReadCloser, *storage.ObjectInfo, error) {
			prefix := source[:len(source)/2]
			reader := io.MultiReader(bytes.NewReader(prefix), chordBrokenReader{})
			return io.NopCloser(reader), &storage.ObjectInfo{Size: int64(len(source))}, nil
		}, 502},
		{"partial-body-then-close-error", good, func(context.Context, string) (io.ReadCloser, *storage.ObjectInfo, error) {
			return chordBrokenCloser{bytes.NewReader(source[:len(source)/2])}, &storage.ObjectInfo{Size: int64(len(source))}, nil
		}, 502},
		{"stat-too-large", good, chordFixtureStore(source, analyzer.MaxChordSourceBytes+1), 413},
		{"stale-duration", chordFixtureRequest(source, 3001), chordFixtureStore(source, int64(len(source))), 409},
		{"invalid-audio", chordFixtureRequest([]byte("not audio"), 2000), chordFixtureStore([]byte("not audio"), 0), 422},
		{"read-error-redacted", good, func(context.Context, string) (io.ReadCloser, *storage.ObjectInfo, error) {
			return nil, nil, fmt.Errorf("storage error contains %s", fixtureChordKey)
		}, 502},
	} {
		t.Run(tt.name, func(t *testing.T) {
			decoder := ""
			if tt.name == "invalid-audio" {
				decoder = fixtureChordFFmpeg(t)
			}
			worker := fixtureChordWorker(t, decoder, `printf '0.000000	2.000000	C\n'`)
			wire := startChordHTTP(t, &analyzerServer{authToken: fixtureChordToken, chords: worker, storage: tt.store})
			body, _ := json.Marshal(tt.req)
			response := assertChordHTTP(t, wire, http.MethodPost, "Bearer "+fixtureChordToken, string(body), tt.status)
			if strings.Contains(response, fixtureChordKey) || strings.Contains(response, good.SourceSHA256) ||
				strings.Contains(response, fixtureChordDiagnostic) || strings.Contains(response, `"segments"`) {
				t.Fatalf("unsafe failure body %q", response)
			}
		})
	}
}

func TestChordHTTPRedactsDecoderLaunchFailure(t *testing.T) {
	source := testWAV(8000, 2)
	worker := fixtureChordWorker(t, filepath.Join(t.TempDir(), "must-not-exist"), "exit 2")
	wire := startChordHTTP(t, &analyzerServer{storage: chordFixtureStore(source, 0), authToken: fixtureChordToken, chords: worker})
	body, err := json.Marshal(chordFixtureRequest(source, 2000))
	if err != nil {
		t.Fatal(err)
	}
	response := assertChordHTTP(t, wire, http.MethodPost, "Bearer "+fixtureChordToken, string(body), http.StatusInternalServerError)
	if strings.TrimSpace(response) != `{"error":"chord analysis failed"}` {
		t.Fatalf("decoder launch error was not redacted: %q", response)
	}
}

func TestChordHTTPRejectsDecoderExpansionAndPlaylist(t *testing.T) {
	// A low sample-rate WAV is small on disk but spans more than 15 minutes.
	const sourceRate = 8000
	const size = (analyzer.MaxChordDurationMS/1000*sourceRate + 80) * 2
	long := append(chordWAVHeader(size), make([]byte, size)...)
	binary.LittleEndian.PutUint32(long[24:], sourceRate)
	binary.LittleEndian.PutUint32(long[28:], sourceRate*2)
	worker := fixtureChordWorker(t, fixtureChordFFmpeg(t), "exit 2")
	wire := startChordHTTP(t, &analyzerServer{authToken: fixtureChordToken, chords: worker, storage: chordFixtureStore(long, int64(len(long)))})
	body, _ := json.Marshal(chordFixtureRequest(long, analyzer.MaxChordDurationMS))
	assertChordHTTP(t, wire, http.MethodPost, "Bearer "+fixtureChordToken, string(body), http.StatusRequestEntityTooLarge)

	var hits atomic.Int32
	sink := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		_, _ = w.Write(testWAV(8000, 2))
	}))
	defer sink.Close()
	playlist := []byte("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n#EXTINF:2.0,\n" + sink.URL + "/other.wav\n#EXT-X-ENDLIST\n")
	wire = startChordHTTP(t, &analyzerServer{authToken: fixtureChordToken, chords: worker, storage: chordFixtureStore(playlist, 0)})
	body, _ = json.Marshal(chordFixtureRequest(playlist, 2000))
	assertChordHTTP(t, wire, http.MethodPost, "Bearer "+fixtureChordToken, string(body), http.StatusUnprocessableEntity)
	if hits.Load() != 0 {
		t.Fatal("playlist reached external input")
	}
}

func TestChordHTTPRejectsMalformedWorkerOutput(t *testing.T) {
	source := testWAV(chordSampleRate, 2)
	body, _ := json.Marshal(chordFixtureRequest(source, 2000))
	for _, tt := range []struct{ name, script string }{
		{"empty", "exit 0"},
		{"nonzero-exit", `printf '0.000000	2.000000	C\n'; printf 'secret worker diagnostic\n' >&2; exit 2`},
		{"overlap-before-rounding", `printf '0.000000	0.900001	N\n0.900000	2.000000	C\n'`},
		{"past-actual-duration", `printf '0.000000	2.000001	C\n'`},
		{"invalid-timestamp", `printf 'NaN	2.000000	C\n'`},
		{"bad-symbol", `printf '0.000000	2.000000	secret worker diagnostic\n'`},
		{"stdout-cap", "exec /usr/bin/yes fixture-output"},
	} {
		t.Run(tt.name, func(t *testing.T) {
			worker := fixtureChordWorker(t, "", tt.script)
			wire := startChordHTTP(t, &analyzerServer{authToken: fixtureChordToken, chords: worker, storage: chordFixtureStore(source, 0)})
			response := assertChordHTTP(t, wire, http.MethodPost, "Bearer "+fixtureChordToken, string(body), http.StatusBadGateway)
			if strings.Contains(response, "secret") || strings.Contains(response, `"segments"`) {
				t.Fatalf("unsafe failure body %q", response)
			}
		})
	}
}

func TestChordHTTPSlotDoesNotQueueAndRecovers(t *testing.T) {
	source := testWAV(chordSampleRate, 2)
	entered, release := make(chan struct{}), make(chan struct{})
	store := chordFixtureStore(source, 0)
	var fetches atomic.Int32
	worker := fixtureChordWorker(t, "", `printf '0.000000	2.000000	C\n'`)
	wire := startChordHTTP(t, &analyzerServer{authToken: fixtureChordToken, chords: worker, storage: chordStoreFunc(func(ctx context.Context, key string) (io.ReadCloser, *storage.ObjectInfo, error) {
		if fetches.Add(1) == 1 {
			close(entered)
			select {
			case <-release:
			case <-ctx.Done():
				return nil, nil, ctx.Err()
			}
		}
		return store(ctx, key)
	})})
	defer func() {
		select {
		case <-release:
		default:
			close(release)
		}
	}()
	client := chordFixtureClient(t, wire)
	req := chordFixtureRequest(source, 2000)
	done := make(chan error, 1)
	go func() { _, err := client.AnalyzeChords(t.Context(), req); done <- err }()
	select {
	case <-entered:
	case <-time.After(5 * time.Second):
		t.Fatal("first request did not acquire slot")
	}
	body, _ := json.Marshal(req)
	assertChordHTTP(t, wire, http.MethodPost, "Bearer "+fixtureChordToken, string(body), http.StatusTooManyRequests)
	if fetches.Load() != 1 {
		t.Fatal("busy request reached storage")
	}
	close(release)
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if _, err := client.AnalyzeChords(t.Context(), req); err != nil || fetches.Load() != 2 {
		t.Fatalf("fresh request after release: reads %d, error %v", fetches.Load(), err)
	}
}

func TestChordHTTPWorkerDeadline(t *testing.T) {
	source := testWAV(chordSampleRate, 2)
	marker := filepath.Join(t.TempDir(), "started")
	worker := fixtureChordWorker(t, "", fmt.Sprintf(": > '%s'\nexec /bin/sleep 60", strings.ReplaceAll(marker, "'", "'\\''")))
	worker.timeout = time.Second
	wire := startChordHTTP(t, &analyzerServer{authToken: fixtureChordToken, chords: worker, storage: chordFixtureStore(source, 0)})
	body, _ := json.Marshal(chordFixtureRequest(source, 2000))
	assertChordHTTP(t, wire, http.MethodPost, "Bearer "+fixtureChordToken, string(body), http.StatusRequestTimeout)
	if _, err := os.Stat(marker); err != nil {
		t.Fatalf("worker never reached its bounded execution phase: %v", err)
	}
	if len(worker.slot) != 0 {
		t.Fatal("timed-out process retained slot")
	}
}

func TestChordHTTPGenuineChordino(t *testing.T) {
	bin := os.Getenv("OMP_TEST_CHORDINO_BIN")
	if bin == "" {
		t.Skip("OMP_TEST_CHORDINO_BIN not set; no operator-installed Chordino in default test gate")
	}
	worker, err := loadChordRuntime(t.Context(), bin, "1.2.0", fixtureChordToken)
	if err != nil {
		t.Fatal(err)
	}
	source := progressionChordWAV(44100)
	req := chordFixtureRequest(source, 16000)
	wire := startChordHTTP(t, &analyzerServer{authToken: fixtureChordToken, chords: worker, storage: chordFixtureStore(source, int64(len(source)))})
	chart, err := chordFixtureClient(t, wire).AnalyzeChords(t.Context(), req)
	if err != nil {
		t.Fatal(err)
	}
	if chart.SourceSHA256 != req.SourceSHA256 || chart.DurationMS != 16000 {
		t.Fatalf("wrong source proof or duration: %+v", chart)
	}
	for i, want := range []string{"C", "G", "Am", "F"} {
		inside := i*4000 + 2000
		got := ""
		for _, segment := range chart.Segments {
			if segment.StartMS <= inside && inside < segment.EndMS {
				got = segment.Symbol
				if i > 0 && (segment.StartMS < i*4000-250 || segment.StartMS > i*4000+250) {
					t.Fatalf("transition at %dms for %s, expected near %dms", segment.StartMS, want, i*4000)
				}
				break
			}
		}
		if got != want {
			t.Fatalf("chord at %d = %q, want %q, chart %+v", inside, got, want, chart.Segments)
		}
	}
	t.Logf("genuine Chordino %s chart: %+v", chart.AnalyzerVersion, chart.Segments)
}

type chordStoreFunc func(context.Context, string) (io.ReadCloser, *storage.ObjectInfo, error)

type chordBrokenReader struct{}

func (chordBrokenReader) Read([]byte) (int, error) {
	return 0, errors.New(fixtureChordDiagnostic)
}

type chordBrokenCloser struct{ io.Reader }

func (chordBrokenCloser) Close() error { return errors.New(fixtureChordDiagnostic) }

func (f chordStoreFunc) GetObject(ctx context.Context, key string) (io.ReadCloser, *storage.ObjectInfo, error) {
	return f(ctx, key)
}

func chordFixtureStore(source []byte, size int64) chordStoreFunc {
	return func(_ context.Context, key string) (io.ReadCloser, *storage.ObjectInfo, error) {
		if key != fixtureChordKey {
			return nil, nil, errors.New("wrong fixture key")
		}
		return io.NopCloser(bytes.NewReader(source)), &storage.ObjectInfo{Size: size}, nil
	}
}

func chordFixtureRequest(source []byte, duration int) analyzer.ChordRequest {
	return analyzer.ChordRequest{StorageKey: fixtureChordKey, DurationMS: duration, SourceSHA256: fmt.Sprintf("sha256:%x", sha256.Sum256(source)), SourceBytes: int64(len(source))}
}

func fixtureChordFFmpeg(t *testing.T) string {
	t.Helper()
	ffmpeg, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Skip("FFmpeg not installed")
	}
	return ffmpeg
}

func fixtureChordWorker(t *testing.T, ffmpeg, script string) *chordRuntime {
	t.Helper()
	bin := filepath.Join(t.TempDir(), "fixture chordino")
	code := `#!/bin/sh
if [ "$#" -eq 1 ] && [ "$1" = --version ]; then
  printf 'chordino 1.2.0 (test fixture)\n'
  exit 0
fi
[ "$#" -eq 3 ] && [ "$1" = --format ] && [ "$2" = lab ] && [ "$3" = "$HOME/normalized.wav" ] || exit 2
[ -z "${ANALYZER_AUTH_TOKEN-}" ] && [ "$HOME" -ef . ] && [ "$VAMP_PATH" = "$HOME" ] || exit 2
[ -f "$3" ] || exit 2
` + script + "\n"
	if err := os.WriteFile(bin, []byte(code), 0700); err != nil {
		t.Fatal(err)
	}
	// Synthetic scripts are injected under the production startup boundary.
	return &chordRuntime{bin: bin, version: "1.2.0", ffmpeg: ffmpeg, slot: make(chan struct{}, 1), timeout: chordTimeout}
}

func startChordHTTP(t *testing.T, s *analyzerServer) *httptest.Server {
	t.Helper()
	wire := httptest.NewServer(s.routes())
	wire.Client().Timeout = 10 * time.Second
	t.Cleanup(wire.Close)
	return wire
}

func chordFixtureClient(t *testing.T, wire *httptest.Server) *analyzer.ServiceClient {
	t.Helper()
	client, err := analyzer.NewServiceClient(analyzer.ServiceConfig{Enabled: true, BaseURL: wire.URL, AuthToken: fixtureChordToken, Client: wire.Client()})
	if err != nil {
		t.Fatal(err)
	}
	return client
}

func assertChordHTTP(t *testing.T, wire *httptest.Server, method, auth, body string, want int) string {
	t.Helper()
	req, err := http.NewRequestWithContext(t.Context(), method, wire.URL+"/chords", strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Content-Type", "application/json")
	if auth != "" {
		req.Header.Set("Authorization", auth)
	}
	resp, err := wire.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	if resp.StatusCode != want {
		t.Fatalf("status %d, want %d; body %s", resp.StatusCode, want, raw)
	}
	return string(raw)
}

func progressionChordWAV(rate int) []byte {
	const seconds = 4
	chords := [][4]int{{48, 60, 64, 67}, {43, 55, 59, 62}, {45, 57, 60, 64}, {41, 53, 57, 60}}
	size := len(chords) * seconds * rate * 2
	wav := append(chordWAVHeader(uint32(size)), make([]byte, size)...)
	binary.LittleEndian.PutUint32(wav[24:], uint32(rate))
	binary.LittleEndian.PutUint32(wav[28:], uint32(rate*2))
	pos := 44
	for _, chord := range chords {
		var frequencies [4]float64
		for i, note := range chord {
			frequencies[i] = 440 * math.Pow(2, float64(note-69)/12)
		}
		for sample := range seconds * rate {
			sec := float64(sample) / float64(rate)
			pulse := math.Mod(sec, .5)
			envelope := math.Max(0, math.Min(1, math.Min(pulse/.008, (seconds-sec)/.012))) * math.Exp(-1.9*pulse)
			var x float64
			for _, freq := range frequencies {
				phase := 2 * math.Pi * sec * freq
				x += math.Sin(phase) + .35*math.Sin(2*phase) + .16*math.Sin(3*phase)
			}
			binary.LittleEndian.PutUint16(wav[pos:], uint16(int16(math.Round(5400*envelope*x))))
			pos += 2
		}
	}
	return wav
}
