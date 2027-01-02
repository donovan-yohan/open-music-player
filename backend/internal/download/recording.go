package download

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
	// Request is the exact ask. An identical repeat finds its job by it.
	Request string `json:"request,omitempty"`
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
