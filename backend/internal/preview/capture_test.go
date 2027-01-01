package preview

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"testing"
)

func TestDownloadSourceAdmission(t *testing.T) {
	var adapter ytdlpPreview
	unexpected := func(*DownloadSource) error {
		t.Fatal("unexpected acquisition")
		return nil
	}
	for _, key := range []string{"https://youtu.be/abcdefghijk", songKey + "&si=tracking", "https://example.invalid/audio"} {
		if err := adapter.withDownloadSource(t.Context(), key, unexpected); !errors.Is(err, errPreviewSource) {
			t.Fatalf("key %q: %v", key, err)
		}
	}
	canceled, cancel := context.WithCancel(t.Context())
	cancel()
	if err := adapter.withDownloadSource(canceled, songKey, unexpected); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
}

func TestDownloadSourceRequiresPublicDomainReceiptBeforeTransfer(t *testing.T) {
	for _, tc := range []struct {
		license, availability string
		allowed               bool
	}{
		{"", "public", false}, {"Standard YouTube License", "public", false},
		{"all-rights-reserved", "public", false}, {"Public Domain remix", "public", false},
		{"cc-zero", "", false}, {"cc-zero", "private", false}, {"cc-zero", "unlisted", false},
		{"cc-zero", "needs_auth", false}, {"cc-zero", "premium_only", false}, {"cc-zero", "subscriber_only", false},
		{"cc-zero", "public", true}, {"CC0 1.0", "public", true}, {"Public Domain", "public", true},
	} {
		t.Run(tc.license+"/"+tc.availability, func(t *testing.T) {
			body := fmt.Sprintf(`echo '{"extractor_key":"Youtube","id":"abcdefghijk","webpage_url":"%s","duration":31,"url":"https://r1.googlevideo.com/a","protocol":"https","ext":"m4a","license":%q,"availability":%q,"formats":[{"url":"unchecked"}],"http_headers":{"x":"untrusted"}}'`, songKey, tc.license, tc.availability)
			tool := filepath.Join(t.TempDir(), "yt-dlp")
			if err := os.WriteFile(tool, []byte("#!/bin/sh\n"+body+"\n"), 0700); err != nil {
				t.Fatal(err)
			}
			adapter := ytdlpPreview{executable: tool}
			var called bool
			err := adapter.withDownloadSource(t.Context(), songKey, func(s *DownloadSource) error {
				called = true
				m := s.Metadata()
				if s.UploadID() != "abcdefghijk" || m["url"] != nil || s.info["formats"] != nil || s.info["http_headers"] != nil {
					t.Fatal("upload identity or metadata boundary lost")
				}
				return nil
			})
			if called != tc.allowed || (tc.allowed && err != nil) || (!tc.allowed && !errors.Is(err, errPreviewSource)) {
				t.Fatalf("allowed=%t called=%t error=%v", tc.allowed, called, err)
			}
		})
	}
}
