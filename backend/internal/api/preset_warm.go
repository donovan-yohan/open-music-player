package api

import (
	"context"
	"math"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/discovery"
	"github.com/openmusicplayer/backend/internal/weekly"
)

// PresetWarm runs only after publication and current-account filtering.
// Record is the optional local CatalogRepository.Record lookup, never a provider.
type PresetWarm struct {
	Enqueue func(context.Context, uuid.UUID, string, []catalog.Record)
	Record  func(context.Context, string, string) (catalog.Record, error)
}

func (p PresetWarm) weekly(ctx context.Context, user uuid.UUID, items []weekly.Item) {
	songs := make([]catalog.Record, 0, len(items))
	for _, item := range items {
		songs = append(songs, catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: item.RecordingMbid, Title: item.Title, Artist: item.Artist, ArtistMBIDs: item.ArtistMbids, DurationMS: item.DurationMS}})
	}
	p.submit(ctx, user, "weekly", songs)
}

func (p PresetWarm) release(ctx context.Context, user uuid.UUID, items []discovery.RadarSong) {
	songs := make([]catalog.Record, 0, len(items))
	for _, item := range items {
		songs = append(songs, catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: item.RecordingMbid, Title: item.Title, Artist: item.Artist, ArtistMBIDs: item.ArtistMBIDs, DurationMS: item.DurationMS, AlbumMBID: item.ReleaseGroupMbid, ReleaseDate: item.FirstRelease.Raw}})
	}
	p.submit(ctx, user, "release", songs)
}

func (p PresetWarm) submit(ctx context.Context, user uuid.UUID, kind string, songs []catalog.Record) {
	// Both published projections cap the list at 20. Share one lookup budget
	// so an unavailable catalog cannot delay the response once per song.
	lookup, cancel := context.WithTimeout(ctx, 250*time.Millisecond)
	defer cancel()
	ready := songs[:0]
	for _, song := range songs {
		if !catalog.ValidID(song.MBID) || strings.TrimSpace(song.Title) == "" || strings.TrimSpace(song.Artist) == "" {
			continue
		}
		if song.DurationMS == 0 && p.Record != nil && lookup.Err() == nil {
			local, err := p.Record(lookup, catalog.Song, song.MBID)
			if err == nil && !local.Deleted && local.Kind == catalog.Song && local.MBID == song.MBID {
				song.DurationMS = local.DurationMS
				if len(song.ArtistMBIDs) == 0 {
					song.ArtistMBIDs = local.ArtistMBIDs
				}
			}
		}
		if song.DurationMS > 0 && song.DurationMS <= math.MaxInt32 {
			ready = append(ready, song)
		}
	}
	if len(ready) > 0 && ctx.Err() == nil {
		work, stop := context.WithTimeout(ctx, time.Second)
		defer stop()
		p.Enqueue(work, user, kind, ready[:len(ready):len(ready)])
	}
}
