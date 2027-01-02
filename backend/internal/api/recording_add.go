package api

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/discovery"
	"github.com/openmusicplayer/backend/internal/download"
	"github.com/openmusicplayer/backend/internal/logger"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
	"github.com/openmusicplayer/backend/internal/preview"
)

const (
	// A busy MusicBrainz must leave time to ask the upload providers.
	recordingIdentityBudget = 3500 * time.Millisecond
	recordingAddBudget      = 30 * time.Second
	recordingQueryLimit     = 512
	// download_jobs and track_metadata_overrides hold names in VARCHAR(500).
	recordingNameLimit = db.TrackMetadataFieldMaxLen
)

var (
	errMusicUnavailable   = errors.New("song details are unavailable right now")
	errEditionMismatch    = errors.New("that release does not hold this recording")
	errRecordingNotFound  = errors.New("recording not found")
	errSourcesUnavailable = errors.New("no upload provider answered")
	errNoSource           = errors.New("no upload matches this recording")
)

type recordingUploadFinder interface {
	SearchUploads(ctx context.Context, facts discovery.RecordingFacts, query, provider string, settled discovery.SettledFacts) discovery.RecordingUploads
	ReadUpload(ctx context.Context, provider, sourceURL string, settled discovery.SettledFacts) (discovery.RecordingUploads, error)
	UploadAccess(ctx context.Context, sourceURL string) discovery.UploadAccess
}

type recordingDownloads interface {
	FindRecordingDownload(ctx context.Context, userID uuid.UUID, mbid, sourceURL string) (db.RecordingDownload, error)
	CreateRecordingDownload(ctx context.Context, userID uuid.UUID, candidate download.SourceCandidate, reason string) (db.RecordingDownload, error)
	EndRecordingDownload(ctx context.Context, userID uuid.UUID, jobID, reason string) error
}

type recordingEnqueuer interface {
	EnsureSourceCandidateWithID(ctx context.Context, jobID, userID string, candidate download.SourceCandidate, mbRecordingID *string) (*download.DownloadJob, error)
	EndJob(ctx context.Context, jobID string, cause error) error
}

// RecordingAddHandlers lets a listener find and add audio for a known song. The
// server supplies every music fact; a client only names the song and, if it
// wants to, one upload.
type RecordingAddHandlers struct {
	Music     *musicbrainz.Client
	Index     *metadataindex.Index // optional
	Uploads   recordingUploadFinder
	Downloads recordingDownloads
	Queue     recordingEnqueuer
}

func (h *RecordingAddHandlers) register(mux *http.ServeMux, withAuth func(http.HandlerFunc) http.HandlerFunc) {
	if h == nil {
		return
	}
	mux.HandleFunc("GET /api/v1/catalog/recordings/{mb_id}/uploads", withAuth(h.GetUploads))
	mux.HandleFunc("POST /api/v1/catalog/recordings/{mb_id}/add", withAuth(h.Add))
}

// recordingSong is a resolved song: what to save, and what to compare uploads to.
type recordingSong struct {
	download.Recording
	facts discovery.RecordingFacts
	link  string // the one upload MusicBrainz ties to this recording
	video bool   // MusicBrainz says this recording is a video, not a song's audio
}

type recordingFactsResponse struct {
	MBID       string `json:"mbid"`
	Title      string `json:"title"`
	Artist     string `json:"artist,omitempty"`
	DurationMs int    `json:"durationMs,omitempty"`
}

type recordingUploadsResponse struct {
	Recording recordingFactsResponse      `json:"recording"`
	Query     string                      `json:"query"`
	Providers []discovery.UploadProvider  `json:"providers"`
	Uploads   []discovery.RecordingUpload `json:"uploads"`
}

// GetUploads handles GET /api/v1/catalog/recordings/{mb_id}/uploads. The query is
// the listener's own words, so it is never logged.
func (h *RecordingAddHandlers) GetUploads(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "private, no-store")
	if _, ok := recordingAddUser(w, r); !ok {
		return
	}
	id, ok := recordingAddID(w, r)
	if !ok {
		return
	}
	query, err := uploadsQuery(r)
	provider, text := query.Get("provider"), strings.TrimSpace(query.Get("q"))
	if err != nil || r.Method != http.MethodGet || (provider != "" && provider != "youtube" && provider != "soundcloud") ||
		len(text) > recordingQueryLimit || !utf8.ValidString(text) || strings.ContainsFunc(text, unicode.IsControl) {
		writeErrorResponse(w, http.StatusBadRequest, "INVALID_REQUEST", "the uploads request is not valid")
		return
	}
	var pasted download.SourceCandidate
	if link := pastedLink(text); link != "" {
		if pasted, err = chosenUpload(link); err != nil || provider != "" && provider != pasted.Provider {
			writeErrorResponse(w, http.StatusBadRequest, "UNSUPPORTED_LINK", "only YouTube and SoundCloud links to one upload are supported")
			return
		}
	}
	ctx, cancel := context.WithTimeout(r.Context(), recordingSourceBudget)
	defer cancel()
	song, settled, err := h.songForUploads(ctx, id, query.Get("editionMbid"), query.Get("indexRef"))
	if err != nil {
		writeRecordingAddError(w, r, err)
		return
	}
	var found discovery.RecordingUploads
	if pasted.SourceURL != "" {
		text = pasted.SourceURL
		if found, err = h.Uploads.ReadUpload(ctx, pasted.Provider, pasted.SourceURL, settled); err != nil {
			writeRecordingAddError(w, r, err)
			return
		}
	} else {
		text = cmp.Or(text, discovery.UploadQuery(song.facts))
		found = h.Uploads.SearchUploads(ctx, song.facts, text, provider, settled)
	}
	writeRecordingAddJSON(w, http.StatusOK, recordingUploadsResponse{
		Recording: recordingFactsResponse{MBID: song.MBID, Title: song.Title, Artist: song.Artist, DurationMs: song.LengthMs},
		Query:     text, Providers: found.Providers, Uploads: found.Uploads,
	})
}

// songForUploads returns as soon as the song's title, artist and length are
// known. If the metadata index has them, a busy MusicBrainz delays nothing:
// settled updates song with its answer, and its upload link, if that has arrived.
func (h *RecordingAddHandlers) songForUploads(ctx context.Context, id uuid.UUID, editionRaw, indexRef string) (*recordingSong, discovery.SettledFacts, error) {
	row := h.indexed(ctx, id, indexRef)
	type answer struct {
		song recordingSong
		err  error
	}
	music := make(chan answer, 1)
	go func() {
		song, err := h.song(ctx, id, uuid.Nil, row, true)
		music <- answer{song, err}
	}()
	song := indexedSong(h.Music, row)
	if edition, err := uuid.Parse(editionRaw); err == nil && row.Title == "" {
		song, _ = h.stored(ctx, id, edition, row)
	}
	known := song.Title != "" && len(song.facts.Artists) > 0 && song.LengthMs > 0
	if !known {
		got := <-music
		if got.err != nil {
			return nil, nil, got.err
		}
		song = got.song
	}
	return &song, func() (discovery.RecordingFacts, string) {
		select {
		case got := <-music:
			if got.err == nil {
				song = got.song
			}
		default:
		}
		return song.facts, song.link
	}, nil
}

// uploadsQuery takes each parameter once. A blank one is the same as none.
func uploadsQuery(r *http.Request) (url.Values, error) {
	query, err := url.ParseQuery(r.URL.RawQuery)
	for key, values := range query {
		if !slices.Contains([]string{"q", "provider", "editionMbid", "indexRef"}, key) || len(values) != 1 {
			return nil, catalog.ErrInvalid
		}
	}
	if query.Has("editionMbid") && !catalog.ValidID(query.Get("editionMbid")) {
		return nil, catalog.ErrInvalid
	}
	return query, err
}

type recordingAddResponse struct {
	JobID         string `json:"jobId,omitempty"`
	Status        string `json:"status,omitempty"`
	TrackID       int64  `json:"trackId,omitempty"`
	RecordingMBID string `json:"recordingMbid"`
	Chosen        string `json:"chosen,omitempty"`
	// Missing names display facts the server could not find, such as
	// trackPosition while MusicBrainz is busy.
	Missing []string `json:"missing,omitempty"`
}

// Add handles POST /api/v1/catalog/recordings/{mb_id}/add.
func (h *RecordingAddHandlers) Add(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "private, no-store")
	user, ok := recordingAddUser(w, r)
	if !ok {
		return
	}
	id, ok := recordingAddID(w, r)
	if !ok {
		return
	}
	var link, editionRaw, indexRef string
	seen, err := catalogBody(w, r, map[string]any{"url": &link, "editionMbid": &editionRaw, "indexRef": &indexRef})
	if err != nil || seen["editionMbid"] && !catalog.ValidID(editionRaw) {
		writeErrorResponse(w, http.StatusBadRequest, "INVALID_REQUEST", "send a JSON object with url, editionMbid and indexRef, all optional")
		return
	}
	var picked download.SourceCandidate
	if seen["url"] {
		if picked, err = chosenUpload(link); err != nil {
			writeErrorResponse(w, http.StatusBadRequest, "INVALID_URL", err.Error())
			return
		}
	}
	if h.Downloads == nil || h.Queue == nil {
		writeErrorResponse(w, http.StatusServiceUnavailable, "DOWNLOAD_UNAVAILABLE", "download processing is unavailable")
		return
	}
	// Closing the app right after tapping Add must not lose the song.
	ctx, cancel := context.WithTimeout(context.WithoutCancel(r.Context()), recordingAddBudget)
	defer cancel()
	state, job, err := h.start(ctx, user, id, picked, editionRaw, indexRef)
	if err == nil && state.TrackID == 0 && job.Status == download.StatusFailed {
		// The worker's last write reached the queue and not the row. Settle the row
		// and start again.
		if err = h.Downloads.EndRecordingDownload(ctx, user, job.ID, job.Error); err == nil {
			state, job, err = h.start(ctx, user, id, picked, editionRaw, indexRef)
		}
	}
	if err != nil {
		writeRecordingAddError(w, r, err)
		return
	}
	if state.TrackID != 0 {
		writeRecordingAddJSON(w, http.StatusOK, recordingAddResponse{TrackID: state.TrackID, RecordingMBID: id.String()})
		return
	}
	saved := state.Download
	writeRecordingAddJSON(w, http.StatusCreated, recordingAddResponse{
		JobID: job.ID, Status: job.Status, RecordingMBID: id.String(),
		Chosen: saved.Candidate.Recording.Chosen, Missing: saved.Candidate.Recording.Missing(),
	})
}

// start finds the song in the Library, or its download, or creates one.
func (h *RecordingAddHandlers) start(ctx context.Context, user, id uuid.UUID, picked download.SourceCandidate, editionRaw, indexRef string) (db.RecordingDownload, *download.DownloadJob, error) {
	// Answer a repeat before asking anyone else. It must work while they are down.
	state, err := h.Downloads.FindRecordingDownload(ctx, user, id.String(), picked.SourceURL)
	if err == nil && !state.Found() {
		state, err = h.create(ctx, user, id, picked, editionRaw, indexRef)
	}
	if err != nil {
		return state, nil, err
	}
	for _, old := range state.Replaced {
		if err := h.Queue.EndJob(ctx, old, download.ErrReplaced); err != nil {
			// The row has ended, so the worker will refuse the job and say why.
			logger.Default().WithComponent("recording_add").Error(ctx, "End a replaced download failed", nil, err)
		}
	}
	if state.TrackID != 0 {
		return state, nil, nil
	}
	// The row is durable, so a failure here leaves a job that a repeat or a restart
	// picks up. Ensure is atomic: it never queues one job twice.
	job, err := h.Queue.EnsureSourceCandidateWithID(ctx, state.Download.Job.ID, user.String(), state.Download.Candidate, nil)
	return state, job, err
}

func (h *RecordingAddHandlers) create(ctx context.Context, user, id uuid.UUID, picked download.SourceCandidate, editionRaw, indexRef string) (db.RecordingDownload, error) {
	// A provider may use up the whole lookup. Saving has its own time.
	lookup, cancel := context.WithTimeout(ctx, recordingSourceBudget)
	defer cancel()
	access := make(chan discovery.UploadAccess, 1)
	if picked.SourceURL != "" {
		go func() { access <- h.Uploads.UploadAccess(lookup, picked.SourceURL) }()
	}
	edition, _ := uuid.Parse(editionRaw)
	song, err := h.song(lookup, id, edition, h.indexed(lookup, id, indexRef), picked.SourceURL == "")
	if err != nil {
		return db.RecordingDownload{}, err
	}
	// The listener may still try an upload that nobody could check.
	if picked.SourceURL != "" && <-access == discovery.AccessProtected {
		return db.RecordingDownload{}, download.ErrProtectedSource
	}
	reason := "upload chosen by the listener for a catalog recording"
	song.Chosen = download.ChosenListener
	if picked.SourceURL == "" {
		reason = "upload matched to a catalog recording"
		song.Chosen = download.ChosenAutomatic
		if picked, err = h.match(lookup, song); err != nil {
			return db.RecordingDownload{}, err
		}
	}
	picked.Title, picked.Artist, picked.Album = song.Title, song.Artist, song.Album
	picked.Recording = &song.Recording
	return h.Downloads.CreateRecordingDownload(ctx, user, picked, reason)
}

// match picks what GetUploads marks automatic for the same song: the first match
// that can be downloaded.
func (h *RecordingAddHandlers) match(ctx context.Context, song recordingSong) (download.SourceCandidate, error) {
	if song.video {
		return download.SourceCandidate{}, errNoSource
	}
	if song.link != "" && h.Uploads.UploadAccess(ctx, song.link) == discovery.AccessOpen {
		return chosenUpload(song.link)
	}
	found := h.Uploads.SearchUploads(ctx, song.facts, discovery.UploadQuery(song.facts), "", func() (discovery.RecordingFacts, string) {
		return song.facts, ""
	})
	at := slices.IndexFunc(found.Uploads, func(u discovery.RecordingUpload) bool { return u.Automatic })
	switch {
	case at >= 0:
		candidate, err := chosenUpload(found.Uploads[at].URL)
		candidate.Uploader, candidate.DurationMs, candidate.ThumbnailURL = found.Uploads[at].Uploader, found.Uploads[at].DurationMs, found.Uploads[at].ThumbnailURL
		return candidate, err
	case found.Failed():
		return download.SourceCandidate{}, errSourcesUnavailable
	}
	return download.SourceCandidate{}, errNoSource
}

// indexed reads the metadata index row the client came from. A stale or foreign
// reference is only a lost hint.
func (h *RecordingAddHandlers) indexed(ctx context.Context, id uuid.UUID, indexRef string) catalog.Record {
	if h.Index != nil && indexRef != "" {
		if row, err := h.Index.SourceRecord(ctx, catalog.Song, id.String(), indexRef); err == nil {
			return row
		}
	}
	return catalog.Record{}
}

// song resolves a recording's facts: the named release's tracklist, then the
// recording itself, each from cache when it can, then the indexed row. A fact
// nobody could confirm stays empty. linked asks for MusicBrainz's own upload
// link, which a tracklist does not carry.
func (h *RecordingAddHandlers) song(ctx context.Context, id, edition uuid.UUID, indexed catalog.Record, linked bool) (recordingSong, error) {
	music, cancel := context.WithTimeout(ctx, recordingIdentityBudget)
	defer cancel()
	var onEdition, recording *musicbrainz.RecordingIdentity
	var err error
	if h.Music != nil {
		if edition != uuid.Nil {
			onEdition, err = h.Music.GetEditionRecording(music, edition, id)
			if errors.Is(err, musicbrainz.ErrNotOnEdition) || errors.Is(err, musicbrainz.ErrNotFound) {
				// The file still lists a song under the ID it had before a merge.
				if song, err := h.stored(ctx, id, edition, indexed); err != nil || song.EditionMBID != "" {
					return song, err
				}
				return recordingSong{}, errEditionMismatch
			}
		}
		if onEdition == nil || linked {
			recording, err = h.Music.GetRecordingIdentity(music, id)
		}
	}
	if onEdition == nil && recording == nil && !errors.Is(err, musicbrainz.ErrNotFound) {
		if song, err := h.stored(ctx, id, edition, indexed); err != nil || song.EditionMBID != "" {
			return song, err
		}
	}
	identity := onEdition
	var release *musicbrainz.RecordingRelease
	switch {
	case onEdition != nil:
		release = &onEdition.Releases[0]
	case recording != nil:
		identity = recording
		if edition == uuid.Nil {
			release = recording.DefaultRelease(indexed.AlbumMBID)
		} else if release = recording.Release(edition.String()); release == nil && !recording.MaybeMoreReleases() {
			return recordingSong{}, errEditionMismatch
		}
	case indexed.Title != "":
		return indexedSong(h.Music, indexed), nil
	case errors.Is(err, musicbrainz.ErrNotFound):
		return recordingSong{}, errRecordingNotFound
	default:
		return recordingSong{}, errMusicUnavailable
	}
	song := recordingSong{
		Recording: download.Recording{
			MBID: id.String(), Title: recordingName(identity.Title), Artist: recordingName(identity.Credit),
			ArtistMBID: identity.ArtistMBID, LengthMs: identity.LengthMs,
			Album: recordingName(indexed.Album), ReleaseGroupMBID: indexed.AlbumMBID, CoverArtURL: h.Music.ReleaseGroupCoverURL(indexed.AlbumMBID),
		},
		facts: discovery.RecordingFacts{Title: identity.Title, Artists: identity.Artists, LengthMs: identity.LengthMs, Version: matchVersion(identity.Version)},
		video: !identity.Audio,
	}
	if release != nil {
		song.Album, song.ReleaseGroupMBID = recordingName(release.Title), release.ReleaseGroupMBID
		song.EditionMBID, song.Disc, song.Track = release.ReleaseMBID, release.Disc, release.Track
		song.CoverArtURL = h.Music.CoverURL(*release)
	}
	// MusicBrainz lists at most 25 releases of a song and not how long each is.
	// The file knows which one the album opens with.
	if edition == uuid.Nil {
		if opened, err := h.stored(ctx, id, edition, indexed); err == nil && opened.EditionMBID != "" && opened.EditionMBID != song.EditionMBID {
			song.Album, song.ReleaseGroupMBID, song.CoverArtURL = opened.Album, opened.ReleaseGroupMBID, opened.CoverArtURL
			song.EditionMBID, song.Disc, song.Track = opened.EditionMBID, opened.Disc, opened.Track
		}
	}
	if recording != nil && recording.URL != nil {
		song.link = *recording.URL
	}
	if song.Title == "" {
		return recordingSong{}, errMusicUnavailable
	}
	return song, nil
}

// stored finds the song's edition, disc and position in the metadata file when
// MusicBrainz can't be asked. Without an edition it takes the one that the
// listener's album opens with. A song that the file can't place comes back
// without an edition.
func (h *RecordingAddHandlers) stored(ctx context.Context, id, edition uuid.UUID, indexed catalog.Record) (recordingSong, error) {
	file, named := &metadataindex.ReleaseReader{Index: h.Index}, edition != uuid.Nil
	if group, err := uuid.Parse(indexed.AlbumMBID); err == nil && !named {
		page, err := file.BrowseReleaseGroupEditions(ctx, group, musicbrainz.DiscoverBrowseMaxLimit, 0)
		if err != nil {
			return recordingSong{}, nil
		}
		if first, ok := musicbrainz.DefaultEdition(page.Results); ok {
			edition = uuid.MustParse(first.ReleaseMBID)
		}
	}
	list, err := file.GetEditionTracklist(ctx, edition)
	if err != nil {
		return recordingSong{}, nil
	}
	at := slices.IndexFunc(list.Tracks, func(t musicbrainz.DiscoverEditionTrack) bool { return t.RecordingMBID == id.String() })
	switch {
	case at < 0 && named:
		return recordingSong{}, errEditionMismatch
	case at < 0:
		return recordingSong{}, nil
	}
	track := list.Tracks[at]
	if indexed.Title == "" { // from an album page: all there is to go by is the printed track
		indexed = catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: id.String(), Title: track.Title, Artist: track.Artist}}
		if track.Duration != nil {
			indexed.DurationMS = *track.Duration
		}
		for _, artist := range track.ArtistCredits {
			indexed.ArtistMBIDs, indexed.Credits = append(indexed.ArtistMBIDs, artist.MBID), append(indexed.Credits, artist.Name)
		}
	}
	indexed.Album, indexed.AlbumMBID = list.Title, list.ReleaseGroupMBID
	song := indexedSong(h.Music, indexed)
	song.EditionMBID, song.Disc, song.Track = list.ReleaseMBID, track.DiscPosition, track.TrackPosition
	return song, nil
}

// indexedSong knows the album but not a release, so it has no track position.
func indexedSong(music *musicbrainz.Client, row catalog.Record) recordingSong {
	artists := row.Credits
	if len(artists) == 0 && row.Artist != "" {
		artists = []string{row.Artist}
	}
	song := recordingSong{
		Recording: download.Recording{
			MBID: row.MBID, Title: recordingName(row.Title), Artist: recordingName(row.Artist), LengthMs: row.DurationMS,
			Album: recordingName(row.Album), ReleaseGroupMBID: row.AlbumMBID, CoverArtURL: music.ReleaseGroupCoverURL(row.AlbumMBID),
		},
		facts: discovery.RecordingFacts{Title: row.Title, Artists: artists, LengthMs: row.DurationMS, Version: matchVersion(row.Version)},
	}
	if len(row.ArtistMBIDs) > 0 {
		song.ArtistMBID = row.ArtistMBIDs[0]
	}
	return song
}

// matchVersion drops the one note that does not name another take.
func matchVersion(version string) string {
	if strings.EqualFold(version, "explicit") {
		return ""
	}
	return version
}

func recordingName(value string) string {
	runes := []rune(strings.TrimSpace(strings.ToValidUTF8(value, "")))
	return string(runes[:min(len(runes), recordingNameLimit)])
}

// chosenUpload applies the rules of POST /downloads, then gives every alias of
// one upload the same address.
func chosenUpload(raw string) (download.SourceCandidate, error) {
	if len(raw) > 4096 {
		return download.SourceCandidate{}, errors.New("url is too long")
	}
	candidate, err := normalizedDirectCandidate(CreateDownloadRequest{URL: raw})
	if err != nil {
		return download.SourceCandidate{}, err
	}
	key := preview.SourceKey(candidate.Provider, candidate.SourceURL)
	if key == "" {
		return candidate, nil
	}
	return normalizedDirectCandidate(CreateDownloadRequest{URL: strings.Replace(key, "https://music.youtube.com/", "https://www.youtube.com/", 1)})
}

var bareLink = regexp.MustCompile(`(?i)^(?:(?:www|m|music)\.)?(?:youtube\.com|youtu\.be|soundcloud\.com)/\S+$|^on\.soundcloud\.com/\S+$`)

// pastedLink returns text as a link if the listener pasted one instead of words.
func pastedLink(text string) string {
	switch {
	case bareLink.MatchString(text):
		return "https://" + text
	case strings.Contains(text, "://") && !strings.ContainsFunc(text, unicode.IsSpace):
		return text
	}
	return ""
}

func recordingAddUser(w http.ResponseWriter, r *http.Request) (uuid.UUID, bool) {
	user := auth.GetUserFromContext(r.Context())
	if user == nil || user.UserID == uuid.Nil {
		writeErrorResponse(w, http.StatusUnauthorized, "UNAUTHORIZED", "authentication required")
		return uuid.Nil, false
	}
	return user.UserID, true
}

func recordingAddID(w http.ResponseWriter, r *http.Request) (uuid.UUID, bool) {
	raw := r.PathValue("mb_id")
	if !catalog.ValidID(raw) {
		writeErrorResponse(w, http.StatusBadRequest, "INVALID_REQUEST", "a canonical recording MBID is required")
		return uuid.Nil, false
	}
	return uuid.MustParse(raw), true
}

func writeRecordingAddJSON(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}

type uploadUsedResponse struct {
	Code    string        `json:"code"`
	Message string        `json:"message"`
	UsedBy  usedRecording `json:"usedBy"`
}

type usedRecording struct {
	RecordingMBID string `json:"recordingMbid"`
	Title         string `json:"title"`
}

func writeRecordingAddError(w http.ResponseWriter, r *http.Request, err error) {
	var used *download.UploadUsedError
	if errors.As(err, &used) {
		writeRecordingAddJSON(w, http.StatusConflict, uploadUsedResponse{"UPLOAD_ALREADY_USED", used.Error(), usedRecording{used.RecordingMBID, used.Title}})
		return
	}
	for _, known := range []struct {
		err    error
		status int
		code   string
	}{
		{errMusicUnavailable, http.StatusServiceUnavailable, "MUSIC_UNAVAILABLE"},
		{errSourcesUnavailable, http.StatusServiceUnavailable, "SOURCES_UNAVAILABLE"},
		{errNoSource, http.StatusConflict, "NO_SOURCE_FOUND"},
		{errEditionMismatch, http.StatusBadRequest, "EDITION_MISMATCH"},
		{download.ErrProtectedSource, http.StatusBadRequest, "PROTECTED_LINK"},
		{errRecordingNotFound, http.StatusNotFound, "RECORDING_NOT_FOUND"},
	} {
		if errors.Is(err, known.err) {
			writeErrorResponse(w, known.status, known.code, known.err.Error())
			return
		}
	}
	// Storage errors carry IDs at most, never what the listener typed.
	logger.Default().WithComponent("recording_add").Error(r.Context(), "Add a recording failed", nil, err)
	writeErrorResponse(w, http.StatusServiceUnavailable, "DOWNLOAD_UNAVAILABLE", "the song could not be queued")
}
