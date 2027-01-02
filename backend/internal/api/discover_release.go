package api

import (
	"cmp"
	"context"
	"errors"
	"net/http"
	"slices"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
)

const (
	discoverReleasePattern = "GET /api/v1/discover/releases/{mb_id}"

	// Two paced reads when neither is cached, and room to ask again.
	discoverReleaseBudget = 10*time.Second + 500*time.Millisecond

	// The shared pacer already keeps provider requests a second apart. During
	// a longer hold it refuses at once, so a repeat must not spin.
	busyPause = 500 * time.Millisecond
)

// ReleaseReader is the reader behind a release page: metadataindex.ReleaseReader
// with a mounted file, or the cached, paced MusicBrainz client alone.
type ReleaseReader interface {
	BrowseReleaseGroupEditions(ctx context.Context, group uuid.UUID, limit, offset int) (*musicbrainz.DiscoverBrowsePage[musicbrainz.DiscoverEdition], error)
	GetEditionTracklist(ctx context.Context, release uuid.UUID) (*musicbrainz.DiscoverEditionTracklist, error)
}

type releaseEdition struct {
	ReleaseMBID    string   `json:"releaseMbid"`
	Date           string   `json:"date,omitempty"`
	Country        string   `json:"country,omitempty"`
	Formats        []string `json:"formats"`
	Disambiguation string   `json:"disambiguation"`
	DiscCount      int      `json:"discCount"`
	TrackCount     *int     `json:"trackCount,omitempty"` // absent unless every disc has a count
}

type openEdition struct {
	releaseEdition
	TrackCount  int    `json:"trackCount"` // songs, counted as the edition list counts them
	CoverArtURL string `json:"coverArtUrl"`
}

type releaseTrack struct {
	Disc          int    `json:"disc"`
	Position      int    `json:"position"`
	Number        string `json:"number,omitempty"` // as printed, such as A1
	Kind          string `json:"kind"`             // track, pregap or data
	Title         string `json:"title"`
	Artist        string `json:"artist,omitempty"`
	RecordingMBID string `json:"recordingMbid,omitempty"`
	DurationMS    *int   `json:"durationMs,omitempty"`
	TrackID       int64  `json:"trackId,omitempty"`
}

type releasePage struct {
	ReleaseGroupMBID  string                     `json:"releaseGroupMbid"`
	Title             string                     `json:"title"`
	Artist            string                     `json:"artist"`
	ArtistCredits     []musicbrainz.ArtistCredit `json:"artistCredits"`
	ReleaseType       string                     `json:"releaseType,omitempty"`
	ReleaseDate       string                     `json:"releaseDate,omitempty"`
	Edition           openEdition                `json:"edition"`
	Editions          []releaseEdition           `json:"editions"`
	EditionsTruncated bool                       `json:"editionsTruncated"`
	Tracks            []releaseTrack             `json:"tracks"`
}

func newReleaseEdition(e musicbrainz.DiscoverEdition) releaseEdition {
	return releaseEdition{ReleaseMBID: e.ReleaseMBID, Date: e.Date, Country: e.Country,
		Formats: append([]string{}, e.Formats...), Disambiguation: e.Disambiguation, DiscCount: e.DiscCount, TrackCount: e.ListedTracks}
}

// discoverRelease answers a whole release page at once, so every client opens
// the same edition and knows which songs are already saved. Without a
// complete tracklist there is no page: an invented order is worse than a retry.
func (h *CatalogHandlers) discoverRelease(_ http.ResponseWriter, r *http.Request, user uuid.UUID) (any, error) {
	q, err := catalogQuery(r, "edition")
	wanted := q.Get("edition")
	if err != nil || q.Has("edition") && !catalog.ValidID(wanted) {
		return nil, catalog.ErrInvalid
	}
	if h.Releases == nil {
		return nil, catalog.ErrUnavailable
	}
	asked := uuid.MustParse(r.PathValue("mb_id"))
	listed, err := whileBusy(r.Context(), func() (*musicbrainz.DiscoverBrowsePage[musicbrainz.DiscoverEdition], error) {
		return h.Releases.BrowseReleaseGroupEditions(r.Context(), asked, musicbrainz.DiscoverBrowseMaxLimit, 0)
	})
	if err != nil {
		return nil, releaseError(err)
	}
	group := asked.String()
	if len(listed.Results) > 0 {
		group = listed.Results[0].ReleaseGroupMBID // another one if MusicBrainz merged the two
	}
	truncated := len(listed.Results) < listed.Total
	if wanted == "" {
		edition, ok := musicbrainz.DefaultEdition(listed.Results)
		if !ok {
			return nil, catalog.ErrNotFound
		}
		wanted = edition.ReleaseMBID
	} else if !truncated && listed.IndexAsOf == nil && !slices.ContainsFunc(listed.Results, func(e musicbrainz.DiscoverEdition) bool { return e.ReleaseMBID == wanted }) {
		return nil, catalog.ErrNotFound
	}
	open, err := whileBusy(r.Context(), func() (*musicbrainz.DiscoverEditionTracklist, error) {
		return h.Releases.GetEditionTracklist(r.Context(), uuid.MustParse(wanted))
	})
	if err != nil {
		return nil, releaseError(err)
	}
	// The list is cut short for some releases, and a stored one can be older
	// than the edition. The edition names its group.
	if open.ReleaseGroupMBID != group {
		return nil, catalog.ErrNotFound
	}

	about := open.Group
	page := releasePage{
		ReleaseGroupMBID: group, Title: cmp.Or(about.Title, open.Title), Artist: about.Artist, ArtistCredits: about.ArtistCredits,
		ReleaseType: about.ReleaseType, ReleaseDate: cmp.Or(about.FirstReleaseDate, open.Date),
		Edition:           openEdition{releaseEdition: newReleaseEdition(open.DiscoverEdition), CoverArtURL: open.CoverArtURL},
		Editions:          make([]releaseEdition, len(listed.Results)),
		EditionsTruncated: truncated,
		Tracks:            make([]releaseTrack, len(open.Tracks)),
	}
	if page.Artist == "" {
		page.Artist, page.ArtistCredits = open.Artist, open.ArtistCredits
	}
	for i, e := range listed.Results {
		page.Editions[i] = newReleaseEdition(e)
	}
	var recordings []string
	for i, t := range open.Tracks {
		page.Tracks[i] = releaseTrack{Disc: t.DiscPosition, Position: t.TrackPosition, Number: t.Number, Kind: t.Kind, Title: t.Title,
			Artist: t.Artist, RecordingMBID: t.RecordingMBID, DurationMS: t.Duration}
		if t.Kind == "track" { // a pregap or data track isn't in the printed count
			page.Edition.TrackCount++
		}
		if t.RecordingMBID != "" {
			recordings = append(recordings, t.RecordingMBID)
		}
	}
	owned, err := h.Repository.Owned(r.Context(), user, recordings)
	if err != nil {
		return nil, err
	}
	for i := range page.Tracks {
		page.Tracks[i].TrackID = owned[page.Tracks[i].RecordingMBID]
	}
	return page, nil
}

// busyTurn lets one waiting read at a time ask again. The pacer admits a
// request a second for everyone, so several pages repeating at once would keep
// other listeners from saving a song.
var busyTurn = make(chan struct{}, 1)

// whileBusy repeats a read that MusicBrainz turned away, for as long as the
// listener's own request lasts. It sheds load in short bursts that often refuse
// most requests, and one refusal would otherwise cost the whole page. Any other
// failure is final.
func whileBusy[T any](ctx context.Context, read func() (T, error)) (T, error) {
	value, err := read()
	for errors.Is(err, musicbrainz.ErrCatalogBusy) {
		select {
		case <-ctx.Done():
			return value, err
		case busyTurn <- struct{}{}: // first come, first served
		}
		func() {
			defer func() { <-busyTurn }()
			select {
			case <-ctx.Done():
			case <-time.After(busyPause):
				value, err = read()
			}
		}()
		if ctx.Err() != nil {
			return value, err
		}
	}
	return value, err
}

func releaseError(err error) error {
	if errors.Is(err, musicbrainz.ErrNotFound) {
		return catalog.ErrNotFound
	}
	return catalog.ErrUnavailable
}
