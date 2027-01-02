package download

import (
	"context"
	"errors"
	"fmt"
	"testing"
)

func TestSaysProtected(t *testing.T) {
	for output, want := range map[string]bool{
		"[soundcloud] Extracting URL: https://soundcloud.com/a/b\nERROR: [soundcloud] 1: This video is DRM protected\n": true,
		"WARNING: [youtube] x: Some formats have been skipped as they are DRM protected\nERROR: [youtube] x: timed out": false,
		"ERROR: [youtube] x: Sign in to confirm you’re not a bot.":                                                      false,
		"": false,
	} {
		if got := SaysProtected(output); got != want {
			t.Errorf("SaysProtected(%q) = %v", output, got)
		}
	}
}

// A protected source fails on its first attempt. Any other failure still gets
// its quick retries.
func TestOnlyAProtectedSourceIsNotRetried(t *testing.T) {
	for _, tt := range []struct {
		name    string
		cause   error
		status  string
		retries int
		calls   []string
	}{
		{"protected", fmt.Errorf("download failed: %w", ErrProtectedSource), StatusFailed, 0, []string{"failed"}},
		{"refused as a bot", errors.New("download failed: yt-dlp failed: ERROR: [youtube] x: Sign in to confirm you’re not a bot."), StatusQueued, 1, []string{"requeue"}},
	} {
		t.Run(tt.name, func(t *testing.T) {
			queue, lifecycle := newTestQueue(t), &recordingJobLifecycle{}
			pool := NewWorkerPool(queue, nil, &WorkerPoolConfig{WorkerCount: workerCountPtr(0), MaxRetries: 3, Lifecycle: lifecycle})
			job, err := queue.Enqueue(t.Context(), "test-user", "https://soundcloud.com/a/b", "soundcloud", nil)
			if err != nil {
				t.Fatal(err)
			}
			pool.handleJobFailure(context.Background(), 0, job, tt.cause)
			got, err := queue.GetJob(t.Context(), job.ID)
			if err != nil || got.Status != tt.status || got.RetryCount != tt.retries || !sameStrings(lifecycle.snapshot(), tt.calls) {
				t.Fatalf("job = %+v, %v; lifecycle = %v", got, err, lifecycle.snapshot())
			}
		})
	}
}
