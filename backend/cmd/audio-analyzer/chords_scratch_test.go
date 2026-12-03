//go:build darwin || linux

package main

import (
	"encoding/json"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"strings"
	"syscall"
	"testing"
)

func TestChordHTTPRedactsScratchWriteFailure(t *testing.T) {
	// RLIMIT_FSIZE is process-wide. Apply it only inside a dedicated test
	// process, and never to the caller or to other fixtures in the package.
	const child = "OMP_TEST_CHORD_SCRATCH_CHILD"
	if os.Getenv(child) != "1" {
		if _, err := exec.LookPath("ffmpeg"); err != nil {
			t.Skip("FFmpeg not installed")
		}
		bin, err := os.Executable()
		if err != nil {
			t.Fatal(err)
		}
		cmd := exec.CommandContext(t.Context(), bin, "-test.run=^TestChordHTTPRedactsScratchWriteFailure$", "-test.v", "-test.timeout=20s")
		cmd.Env = []string{child + "=1", "PATH=" + os.Getenv("PATH"), "TMPDIR=" + t.TempDir()}
		if out, err := cmd.CombinedOutput(); err != nil || !strings.Contains(string(out), "scratch limit exercised") {
			t.Fatalf("scratch fault child: %v\n%s", err, out)
		}
		return
	}

	source := testWAV(8000, 2)
	worker := fixtureChordWorker(t, fixtureChordFFmpeg(t), `printf '0.000000	2.000000	C\n'`)
	wire := startChordHTTP(t, &analyzerServer{storage: chordFixtureStore(source, 0), authToken: fixtureChordToken, chords: worker})
	client := chordFixtureClient(t, wire)
	req := chordFixtureRequest(source, 2000)
	if _, err := client.AnalyzeChords(t.Context(), req); err != nil {
		t.Fatalf("valid audio control before the scratch fault: %v", err)
	}

	// The source fits as-is. The same audio expanded to canonical PCM cannot
	// fit, but FFmpeg writes to a pipe; the failing write is our WAV file sink.
	const limit = 48 << 10
	if len(source) >= limit || 44+2*chordSampleRate*chordSampleBytes <= limit {
		t.Fatal("invalid scratch fault dimensions")
	}
	var original syscall.Rlimit
	if err := syscall.Getrlimit(syscall.RLIMIT_FSIZE, &original); err != nil {
		t.Fatal(err)
	}
	signal.Ignore(syscall.SIGXFSZ)
	restricted := original
	restricted.Cur = limit
	if err := syscall.Setrlimit(syscall.RLIMIT_FSIZE, &restricted); err != nil {
		t.Fatal(err)
	}
	defer func() {
		if err := syscall.Setrlimit(syscall.RLIMIT_FSIZE, &original); err != nil {
			t.Error(err)
		}
	}()
	body, err := json.Marshal(req)
	if err != nil {
		t.Fatal(err)
	}
	response := assertChordHTTP(t, wire, http.MethodPost, "Bearer "+fixtureChordToken, string(body), http.StatusInternalServerError)
	if strings.TrimSpace(response) != `{"error":"chord analysis failed"}` {
		t.Fatalf("scratch error was not redacted: %q", response)
	}
	if err := syscall.Setrlimit(syscall.RLIMIT_FSIZE, &original); err != nil {
		t.Fatal(err)
	}
	if _, err := client.AnalyzeChords(t.Context(), req); err != nil {
		t.Fatalf("valid audio control after restoring scratch capacity: %v", err)
	}
	t.Log("scratch limit exercised")
}
