package taste

import (
	"cmp"
	"slices"
	"strings"
)

type Source string

const (
	YouTube Source = "youtube"
	Spotify Source = "spotify"
)

// The source selections are durable. Their union is derived, never written back
// as either import: removing a stronger version must reveal the original weight.
type Imports struct {
	YouTube []Song
	Spotify []Song
}

func CompareSongs(a, b Song) int {
	return cmp.Or(cmp.Compare(b.Weight, a.Weight), strings.Compare(a.Artist, b.Artist), strings.Compare(a.Title, b.Title))
}

func (i Imports) Combined() []Song {
	if len(i.Spotify) == 0 {
		return i.YouTube
	}
	if len(i.YouTube) == 0 {
		return i.Spotify
	}
	return MergeSongs(i.YouTube, i.Spotify)
}

// MergeSongs keeps the strongest evidence per exact credit without changing
// either input. A local play of a reviewed song is not a second artist sample.
func MergeSongs(a, b []Song) []Song {
	songs := slices.Concat(a, b)
	slices.SortFunc(songs, CompareSongs)
	seen := make(map[[2]string]bool, len(songs))
	return slices.DeleteFunc(songs, func(song Song) bool {
		key := [2]string{Key(song.Artist), Key(song.Title)}
		if seen[key] {
			return true
		}
		seen[key] = true
		return false
	})
}

type SelectionSummary struct {
	SongCount   int    `json:"songCount"`
	ArtistCount int    `json:"artistCount"`
	Samples     []Song `json:"samples"`
}

func (i Imports) Summaries() map[Source]SelectionSummary {
	return map[Source]SelectionSummary{
		YouTube: summarize(i.YouTube),
		Spotify: summarize(i.Spotify),
	}
}

func summarize(songs []Song) SelectionSummary {
	artists := (Profile{Songs: songs}).Index().Artists
	s := SelectionSummary{SongCount: len(songs), ArtistCount: len(artists), Samples: []Song{}}
	for _, a := range artists[:min(MaxLookups, len(artists))] {
		s.Samples = append(s.Samples, a.Sample)
	}
	return s
}
