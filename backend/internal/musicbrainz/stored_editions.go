package musicbrainz

import (
	"encoding/json"
	"slices"
)

// StoredGroup is a release group as a metadata snapshot keeps it, in the shape
// of a web service reply. Its editions pass the same checks as live ones and
// mean the same. What repeats is left out: an edition without an artist credit
// has its group's, and a track without one has its edition's. So is the ID of a
// track's place on its disc, which nothing reads and doesn't compress.
type StoredGroup struct{ editions []discoverReleaseProviderRow }

func ReadStoredGroup(group []byte) (*StoredGroup, error) {
	var about discoverReleaseProviderRow
	var stored struct {
		Releases []discoverReleaseProviderRow `json:"releases"`
	}
	if json.Unmarshal(group, &about.ReleaseGroup) != nil || json.Unmarshal(group, &stored) != nil || stored.Releases == nil {
		return nil, errInvalidDiscoverResponse
	}
	for i := range stored.Releases {
		row := &stored.Releases[i]
		row.ReleaseGroup, row.stored = about.ReleaseGroup, true
		if row.ArtistCredit == nil {
			row.ArtistCredit = about.ReleaseGroup.ArtistCredit
		}
	}
	return &StoredGroup{editions: stored.Releases}, nil
}

// Editions lists every edition in the order MusicBrainz pages through them.
func (g *StoredGroup) Editions() ([]DiscoverEdition, error) {
	editions := make([]DiscoverEdition, len(g.editions))
	for i, row := range g.editions {
		var err error
		if editions[i], err = new(Client).discoverEditionRow(row); err != nil {
			return nil, err
		}
	}
	usual := usualLength(editions)
	for i := range editions {
		editions[i].Group.UsualLength = usual
	}
	return editions, nil
}

// Tracklist reads the stored discs of one edition. The edition itself is
// described only in its group.
func (g *StoredGroup) Tracklist(release []byte) (*DiscoverEditionTracklist, error) {
	var stored struct {
		ID    string           `json:"id"`
		Media []discoverMedium `json:"media"`
	}
	if json.Unmarshal(release, &stored) != nil {
		return nil, errInvalidDiscoverResponse
	}
	i := slices.IndexFunc(g.editions, func(row discoverReleaseProviderRow) bool { return row.ID == stored.ID })
	if i < 0 || len(g.editions[i].Media) != len(stored.Media) {
		return nil, errInvalidDiscoverResponse
	}
	row := g.editions[i]
	row.Media = slices.Clone(row.Media)
	for i := range row.Media {
		medium, disc := &row.Media[i], stored.Media[i]
		medium.Tracks, medium.Pregap, medium.DataTracks = disc.Tracks, disc.Pregap, disc.DataTracks
		for _, tracks := range [][]discoverProviderTrack{disc.Tracks.rows, disc.DataTracks} {
			for j := range tracks {
				tracks[j].inherit(row.ArtistCredit)
			}
		}
		if disc.Pregap != nil {
			disc.Pregap.inherit(row.ArtistCredit)
		}
	}
	return new(Client).discoverTracklist(row)
}

func (t *discoverProviderTrack) inherit(credit []discoverArtistCredit) {
	if t.ArtistCredit == nil {
		t.ArtistCredit = credit
	}
}
