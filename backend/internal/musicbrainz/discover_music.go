package musicbrainz

import (
	"cmp"
	"context"
	"net/url"
	"strings"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/textfold"
)

type discoverMusicRow struct {
	ID               string                 `json:"id"`
	Title            string                 `json:"title"`
	Name             string                 `json:"name"` // artists
	Disambiguation   string                 `json:"disambiguation"`
	Score            int                    `json:"score"`
	Count            int                    `json:"count"` // releases in a release group
	Length           int                    `json:"length"`
	Video            bool                   `json:"video"`
	FirstReleaseDate string                 `json:"first-release-date"`
	ArtistCredit     []discoverArtistCredit `json:"artist-credit"`
	Aliases          []struct {
		Name string `json:"name"`
	} `json:"aliases"`
	PrimaryType string                 `json:"primary-type"`
	Releases    []discoverMusicRelease `json:"releases"`
}

type discoverMusicRelease struct {
	Title  string `json:"title"`
	Status string `json:"status"`
	Date   string `json:"date"`
	Group  struct {
		ID             string   `json:"id"`
		Title          string   `json:"title"`
		SecondaryTypes []string `json:"secondary-types"`
	} `json:"release-group"`
}

// SearchMusic reads the first page of one kind, as the metadata index would
// describe it. Like other Discover pages it makes at most one paced request,
// never a retry, and caches only a complete, valid response. An artist ID
// limits it to work credited to that artist; the text may then be empty.
func (c *Client) SearchMusic(ctx context.Context, kind, text, artist string) ([]catalog.Record, error) {
	path, rows, title, other := "", "", "", "artist"
	switch kind {
	case catalog.Artist:
		path, rows, title, other = "/artist", "artists", "artist", "alias"
	case catalog.Album:
		path, rows, title = "/release-group", "release-groups", "releasegroup"
	case catalog.Song:
		path, rows, title = "/recording", "recordings", "recording"
	default:
		return nil, ErrInvalidDiscoverBrowse
	}
	if artist != "" && (!validDiscoverID(artist) || kind == catalog.Artist) || artist == "" && strings.TrimSpace(text) == "" {
		return nil, ErrInvalidDiscoverBrowse
	}
	page, err := readDiscoverPage(ctx, c, path, url.Values{"query": {discoverMusicQuery(title, other, text, artist)}},
		"count", "offset", rows, DiscoverBrowseMaxLimit, 0, DiscoverSearchMaxResults, func(row discoverMusicRow) (*catalog.Record, error) {
			return row.record(kind, artist)
		})
	if err != nil {
		return nil, err
	}
	var out []catalog.Record
	for _, r := range page.Results {
		if r != nil {
			out = append(out, *r)
		}
	}
	return out, nil
}

// Every typed word has to be somewhere in the name or the credit. Quoted,
// they are data and can't become provider query syntax.
func discoverMusicQuery(title, other, text, artist string) string {
	var terms []string
	if artist != "" {
		terms = append(terms, "arid:"+artist)
	}
	if text = strings.TrimSpace(text); artist != "" && text != "" {
		return title + `:"` + discoverTitleLiteral.Replace(text) + `" AND ` + terms[0]
	}
	for _, word := range strings.Fields(text) {
		// A lone dash or ampersand matches nothing and would empty the page.
		if textfold.Words(word) == "" && textfold.Words(text) != "" {
			continue
		}
		literal := `:"` + discoverTitleLiteral.Replace(word) + `"`
		terms = append(terms, "("+title+literal+" OR "+other+literal+")")
	}
	return strings.Join(terms, " AND ")
}

func (row discoverMusicRow) record(kind, artist string) (*catalog.Record, error) {
	r := &catalog.Record{Identity: catalog.Identity{Kind: kind, MBID: row.ID, Title: row.Title, Version: row.Disambiguation,
		DurationMS: row.Length, ReleaseDate: row.FirstReleaseDate}, Weight: row.Count}
	if kind == catalog.Artist {
		r.Title, r.Weight = row.Name, row.Score
	}
	if !validDiscoverID(r.MBID) || strings.TrimSpace(r.Title) == "" || row.Length < 0 {
		return nil, errInvalidDiscoverResponse
	}
	for _, alias := range row.Aliases {
		r.Aliases = append(r.Aliases, alias.Name)
	}
	if kind == catalog.Artist {
		return r, nil
	}
	id, _ := uuid.Parse(artist)
	if len(row.ArtistCredit) == 0 || artist != "" && !discoverHasCredit(row.ArtistCredit, id) {
		return nil, errInvalidDiscoverResponse
	}
	r.ReleaseType = knownReleaseType(row.PrimaryType)
	r.Artist, _, _ = projectDiscoverCredits(row.ArtistCredit)
	for _, credit := range row.ArtistCredit[:min(len(row.ArtistCredit), maxArtistCredits)] {
		if !validDiscoverID(credit.Artist.ID) {
			return nil, errInvalidDiscoverResponse
		}
		r.ArtistMBIDs = append(r.ArtistMBIDs, credit.Artist.ID)
	}
	if kind == catalog.Song {
		if row.Video {
			return nil, nil // the index has no music videos either
		}
		r.Weight = len(row.Releases)
		if first := firstAlbum(row.Releases); first != nil {
			r.Album, r.AlbumMBID = cmp.Or(first.Group.Title, first.Title), first.Group.ID
		}
	}
	return r, nil
}

// knownReleaseType keeps only the types clients have a word for.
func knownReleaseType(s string) string {
	switch s {
	case "Album", "EP", "Single", "Broadcast", "Other":
		return s
	}
	return ""
}

// firstAlbum prefers the earliest official release that isn't a compilation
// or live album, so a song isn't shown with the cover of a party mix.
func firstAlbum(releases []discoverMusicRelease) *discoverMusicRelease {
	rank := func(r *discoverMusicRelease) (n int) {
		if !strings.EqualFold(r.Status, "official") {
			n += 2
		}
		if len(r.Group.SecondaryTypes) > 0 {
			n++
		}
		return n
	}
	var best *discoverMusicRelease
	for i := range releases {
		r := &releases[i]
		if !validDiscoverID(r.Group.ID) {
			continue
		}
		// "~" sorts an unknown date after every real one.
		if best == nil || cmp.Or(cmp.Compare(rank(r), rank(best)), cmp.Compare(cmp.Or(r.Date, "~"), cmp.Or(best.Date, "~"))) < 0 {
			best = r
		}
	}
	return best
}
