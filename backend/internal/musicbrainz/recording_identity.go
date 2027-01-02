package musicbrainz

import (
	"cmp"
	"context"
	"encoding/json"
	"fmt"
	"net/url"
	"slices"

	"github.com/google/uuid"
)

// ErrNotOnEdition reports a release that does not hold the requested recording.
var ErrNotOnEdition = fmt.Errorf("recording is not on that release")

// RecordingIdentity is one recording as MusicBrainz credits it, with the
// releases it appears on.
type RecordingIdentity struct {
	RecordingSource
	Credit     string // The whole artist credit, join phrases included.
	ArtistMBID string // The first credited artist.
	Releases   []RecordingRelease
}

// RecordingRelease is one placement of a recording.
type RecordingRelease struct {
	MBID, GroupMBID, Title string
	Status, Date           string
	PrimaryType            string
	Compilation            bool // Any secondary type: compilation, live, soundtrack and so on.
	HasCover               bool // Known only for a release read on its own.
	Disc, Track            int  // Zero when MusicBrainz did not say.
}

type recordingIdentityRow struct {
	ID           string                       `json:"id"`
	ArtistCredit []discoverArtistCredit       `json:"artist-credit"`
	Releases     []discoverReleaseProviderRow `json:"releases"`
}

// GetRecordingIdentity reads one recording with its links and placements in a
// single request. The response is cached, so a later add or an outage reuses it.
func (c *Client) GetRecordingIdentity(ctx context.Context, id uuid.UUID) (*RecordingIdentity, error) {
	if id == uuid.Nil {
		return nil, ErrInvalidDiscoverBrowse
	}
	params := url.Values{"fmt": {"json"}, "inc": {"artist-credits media release-groups releases url-rels"}}
	reqURL := baseURL + "/recording/" + id.String() + "?" + params.Encode()
	return readDiscoverBrowse(ctx, c, reqURL, recordingSourceMaxBytes, searchTTL, func(ctx context.Context) ([]byte, error) {
		return c.requestWithRetry(ctx, reqURL)
	}, func(body []byte) (*RecordingIdentity, error) {
		source, err := selectRecordingSource(body, id.String())
		if err != nil {
			return nil, err
		}
		var row recordingIdentityRow
		if err := json.Unmarshal(body, &row); err != nil {
			return nil, fmt.Errorf("invalid recording identity response: %w", err)
		}
		out := &RecordingIdentity{RecordingSource: *source}
		out.setCredit(row.ArtistCredit)
		for _, release := range row.Releases {
			if !validDiscoverID(release.ID) {
				continue
			}
			placed := release.placement()
			for _, medium := range release.Media {
				if len(medium.Tracks.rows) > 0 && medium.Tracks.rows[0].Position != nil {
					placed.Disc, placed.Track = medium.Position, *medium.Tracks.rows[0].Position
					break
				}
			}
			out.Releases = append(out.Releases, placed)
		}
		return out, nil
	})
}

// GetEditionRecording reads one recording from one concrete release. It shares
// the cached tracklist an album page already loaded. The facts are the
// recording's own: a release can print another title or artist name.
func (c *Client) GetEditionRecording(ctx context.Context, edition, recording uuid.UUID) (*RecordingIdentity, error) {
	if edition == uuid.Nil || recording == uuid.Nil {
		return nil, ErrInvalidDiscoverBrowse
	}
	reqURL := editionTracklistURL(edition)
	row, err := readDiscoverBrowse(ctx, c, reqURL, discoverTracklistMaxBytes, entityLookupTTL, func(ctx context.Context) ([]byte, error) {
		return c.fetchDiscoverTracklist(ctx, reqURL)
	}, func(body []byte) (*discoverReleaseProviderRow, error) {
		// Apply the album page's rules, so either reader can fill the cache.
		row, _, err := c.decodeEditionTracklist(body, edition)
		return row, err
	})
	if err != nil {
		return nil, err
	}
	slices.SortFunc(row.Media, func(a, b discoverMedium) int { return cmp.Compare(a.Position, b.Position) })
	for _, medium := range row.Media {
		for _, track := range append(slices.Clone(medium.Tracks.rows), medium.DataTracks...) {
			if track.Recording.ID != recording.String() {
				continue
			}
			placed := row.placement()
			placed.Disc, placed.Track = medium.Position, *track.Position
			out := &RecordingIdentity{Releases: []RecordingRelease{placed}}
			out.Title = cmp.Or(track.Recording.Title, track.Title)
			out.LengthMs = track.Recording.Length
			if out.LengthMs == 0 && track.Length != nil {
				out.LengthMs = *track.Length
			}
			out.Version = track.Recording.Disambiguation
			out.Audio = track.Recording.Video != nil && !*track.Recording.Video
			credit := track.Recording.ArtistCredit
			if len(credit) == 0 {
				credit = track.ArtistCredit
			}
			for _, artist := range credit {
				out.Artists = append(out.Artists, cmp.Or(artist.Name, artist.Artist.Name))
			}
			out.setCredit(credit)
			return out, nil
		}
	}
	return nil, ErrNotOnEdition
}

func (r *RecordingIdentity) setCredit(rows []discoverArtistCredit) {
	credit, artists, _ := projectDiscoverCredits(rows)
	r.Credit = credit
	if len(artists) > 0 {
		r.ArtistMBID = artists[0].MBID
	}
}

func (row discoverReleaseProviderRow) placement() RecordingRelease {
	return RecordingRelease{
		MBID: row.ID, GroupMBID: row.ReleaseGroup.ID, Title: row.Title, Status: row.Status, Date: row.Date,
		PrimaryType: row.ReleaseGroup.PrimaryType, Compilation: len(row.ReleaseGroup.SecondaryTypes) > 0,
		HasCover: row.CoverArtArchive.Front,
	}
}

// Release picks the placement to show when the listener named none. group, if
// known, is the album they saw; another album must not replace it.
func (r *RecordingIdentity) Release(group string) *RecordingRelease {
	releases := slices.DeleteFunc(slices.Clone(r.Releases), func(release RecordingRelease) bool {
		return group != "" && release.GroupMBID != group
	})
	if len(releases) == 0 {
		return nil
	}
	rank := func(release RecordingRelease) int {
		switch {
		case release.Status != "Official":
			return 4
		case release.Compilation:
			return 3
		case release.PrimaryType == "Album" || release.PrimaryType == "EP":
			return 0
		case release.PrimaryType == "Single":
			return 1
		}
		return 2
	}
	date := func(release RecordingRelease) string { return cmp.Or(release.Date, "9999") }
	return &slices.SortedFunc(slices.Values(releases), func(a, b RecordingRelease) int {
		return cmp.Or(cmp.Compare(rank(a), rank(b)), cmp.Compare(date(a), date(b)), cmp.Compare(a.MBID, b.MBID))
	})[0]
}

// ReleaseGroupCoverURL is the album's cover. Any edition with art supplies it.
func (c *Client) ReleaseGroupCoverURL(group string) string {
	return c.releaseGroupCoverArtURL(releaseGroupID(group))
}
