package download

import "strings"

// ErrProtectedSource means the provider copy-protects the upload. Nothing here
// tries to get around that, and no retry can change it.
var ErrProtectedSource error = protectedSource{}

type protectedSource struct{}

func (protectedSource) Error() string   { return "this upload is protected and can't be downloaded" }
func (protectedSource) Retryable() bool { return false }

// SaysProtected finds that refusal in the output of a failed yt-dlp run. Only an
// error counts: for ordinary videos yt-dlp warns about single protected formats.
func SaysProtected(output string) bool {
	for line := range strings.Lines(output) {
		if strings.HasPrefix(line, "ERROR:") && strings.Contains(line, "DRM protect") {
			return true
		}
	}
	return false
}
