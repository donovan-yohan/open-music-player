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
	DiscoverEdition
	PrimaryType string
	Compilation bool // Any secondary type: compilation, live, soundtrack and so on.
	HasCover    bool // Known only for a release read on its own.
	Disc, Track int  // Zero when MusicBrainz did not say.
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
			placed, err := c.placement(release)
			if err != nil {
				continue // One unusable release says nothing about the recording.
			}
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
			placed, err := c.placement(*row)
			if err != nil {
				return nil, err
			}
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

func (c *Client) placement(row discoverReleaseProviderRow) (RecordingRelease, error) {
	edition, err := c.discoverEditionRow(row)
	return RecordingRelease{
		DiscoverEdition: edition, PrimaryType: row.ReleaseGroup.PrimaryType,
		Compilation: len(row.ReleaseGroup.SecondaryTypes) > 0, HasCover: row.CoverArtArchive.Front,
	}, err
}

// MaybeMoreReleases reports that MusicBrainz may have cut the release list, so
// a missing release is not proof of anything.
func (r *RecordingIdentity) MaybeMoreReleases() bool { return len(r.Releases) >= 25 }

// Release returns the recording's placement on one release, or nil.
func (r *RecordingIdentity) Release(edition string) *RecordingRelease {
	for i := range r.Releases {
		if r.Releases[i].ReleaseMBID == edition {
			return &r.Releases[i]
		}
	}
	return nil
}

// DefaultRelease picks the placement to save when the listener named none. group
// is the album they saw, if known: a song is never moved to another one, and the
// list may be cut before that album. Within one album DefaultEdition decides, so
// a song is saved from the edition its release page opens.
func (r *RecordingIdentity) DefaultRelease(group string) *RecordingRelease {
	groups := make(map[string][]DiscoverEdition)
	for _, release := range r.Releases {
		groups[release.ReleaseGroupMBID] = append(groups[release.ReleaseGroupMBID], release.DiscoverEdition)
	}
	if group != "" {
		groups = map[string][]DiscoverEdition{group: groups[group]}
	}
	rank := func(release *RecordingRelease) int {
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
	var best *RecordingRelease
	for _, editions := range groups {
		edition, ok := DefaultEdition(editions)
		if !ok {
			continue
		}
		release := r.Release(edition.ReleaseMBID)
		if best == nil || cmp.Or(cmp.Compare(rank(release), rank(best)), compareEditions(edition, best.DiscoverEdition),
			cmp.Compare(edition.ReleaseMBID, best.ReleaseMBID)) < 0 {
			best = release
		}
	}
	return best
}

// CoverURL is the cover of one placement. An edition without its own front image
// takes the album's, which any edition with art supplies.
func (c *Client) CoverURL(release RecordingRelease) string {
	if release.HasCover {
		return c.GetCoverArtURL(release.ReleaseMBID)
	}
	return c.ReleaseGroupCoverURL(release.ReleaseGroupMBID)
}

// ReleaseGroupCoverURL is the album's cover.
func (c *Client) ReleaseGroupCoverURL(group string) string {
	if !validDiscoverID(group) {
		return ""
	}
	return c.releaseGroupCoverArtURL(releaseGroupID(group))
}
