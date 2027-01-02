package download

import "strings"

// How the source of a recording was picked.
const (
	// ChosenAutomatic means the server's own matcher accepted the upload.
	ChosenAutomatic = "automatic"
	// ChosenListener means one account picked the upload. It says what that
	// listener wants the song to be and proves nothing for anyone else.
	ChosenListener = "listener"
)

// RecordingLengthToleranceMs is how far an upload may differ from the recording
// before it counts as another take.
const RecordingLengthToleranceMs = 3000

// ErrReplaced ends a download that a newer choice for the same song replaced.
var ErrReplaced error = replacedError{}

type replacedError struct{}

func (replacedError) Error() string   { return "a newer choice for this song replaced this download" }
func (replacedError) Retryable() bool { return false }

// Replaced reports whether a newer choice ended the job. The queue keeps only an
// error's text, and a job that was already saving wraps it.
func (j *DownloadJob) Replaced() bool {
	return j.Status == StatusFailed && strings.HasSuffix(j.Error, ErrReplaced.Error())
}

// UploadUsedError refuses an upload that the account's Library already has as
// another song. One upload is one track, so the new song would replace the old.
type UploadUsedError struct{ RecordingMBID, Title string }

func (e *UploadUsedError) Error() string { return `this upload is already saved as "` + e.Title + `"` }
func (*UploadUsedError) Retryable() bool { return false }

// Recording is the catalog song a job was asked for. The server resolves it when
// the job is created and it travels with the job, so a retry, a restart or the
// provider's own title cannot change what is saved.
type Recording struct {
	MBID             string `json:"mbid"`
	Title            string `json:"title"`
	Artist           string `json:"artist,omitempty"`
	ArtistMBID       string `json:"artistMbid,omitempty"`
	LengthMs         int    `json:"lengthMs,omitempty"`
	Album            string `json:"album,omitempty"`
	ReleaseGroupMBID string `json:"releaseGroupMbid,omitempty"`
	EditionMBID      string `json:"editionMbid,omitempty"`
	Disc             int    `json:"disc,omitempty"`
	Track            int    `json:"track,omitempty"`
	CoverArtURL      string `json:"coverArtUrl,omitempty"`
	Chosen           string `json:"chosen"`
}

// Missing names the display facts the server could not resolve.
func (r Recording) Missing() []string {
	var missing []string
	for _, fact := range []struct {
		name  string
		known bool
	}{
		{"album", r.Album != ""},
		{"edition", r.EditionMBID != ""},
		{"trackPosition", r.Track > 0},
		{"cover", r.CoverArtURL != ""},
	} {
		if !fact.known {
			missing = append(missing, fact.name)
		}
	}
	return missing
}

// Verifies reports whether audio of this measured length proves the recording
// for everyone. Only an automatic match can, never a listener's pick.
func (r Recording) Verifies(measuredMs int) bool {
	delta := measuredMs - r.LengthMs
	return r.Chosen == ChosenAutomatic && r.LengthMs > 0 && measuredMs > 0 &&
		delta <= RecordingLengthToleranceMs && delta >= -RecordingLengthToleranceMs
}
