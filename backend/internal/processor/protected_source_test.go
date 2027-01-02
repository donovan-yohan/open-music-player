package processor

import (
	"errors"
	"os"
	"path/filepath"
	"testing"

	"github.com/openmusicplayer/backend/internal/download"
)

func TestProcessReportsAProtectedSource(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "yt-dlp"), []byte(`#!/bin/sh
echo '[soundcloud] Extracting URL: https://soundcloud.com/a/b'
echo 'ERROR: [soundcloud] 1: This video is DRM protected' >&2
exit 1
`), 0o700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
	p := &Processor{storage: &fakeObjectStorage{}}
	job := &download.DownloadJob{ID: "job", URL: "https://soundcloud.com/a/b", SourceType: "soundcloud"}
	if err := p.Process(t.Context(), job, func(int) {}); !errors.Is(err, download.ErrProtectedSource) {
		t.Fatalf("Process() = %v, want ErrProtectedSource", err)
	}
}
