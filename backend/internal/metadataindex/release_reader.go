package metadataindex

import (
	"context"
	"errors"
	"sync/atomic"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
)

// Editions reads the editions of a release group and the tracks of one of them.
type Editions interface {
	BrowseReleaseGroupEditions(ctx context.Context, group uuid.UUID, limit, offset int) (*musicbrainz.DiscoverBrowsePage[musicbrainz.DiscoverEdition], error)
	GetEditionTracklist(ctx context.Context, release uuid.UUID) (*musicbrainz.DiscoverEditionTracklist, error)
}

// ReleaseReader answers from the mounted file, and asks MusicBrainz only for a
// group or an edition the file doesn't have or can't read.
type ReleaseReader struct {
	Index      *Index // nil, or one without tracklists, leaves everything to Live
	Live       Editions
	Unreadable func(error) // hears about a damaged or stuck file at most once a minute

	heard atomic.Int64
}

// A read takes a few milliseconds. One that takes this long is stuck behind a
// failing disk, and MusicBrainz may still answer.
const localBudget = 2 * time.Second

func (r *ReleaseReader) BrowseReleaseGroupEditions(ctx context.Context, group uuid.UUID, limit, offset int) (*musicbrainz.DiscoverBrowsePage[musicbrainz.DiscoverEdition], error) {
	return fileFirst(ctx, r, func(ctx context.Context, from Editions) (*musicbrainz.DiscoverBrowsePage[musicbrainz.DiscoverEdition], error) {
		return from.BrowseReleaseGroupEditions(ctx, group, limit, offset)
	})
}

func (r *ReleaseReader) GetEditionTracklist(ctx context.Context, release uuid.UUID) (*musicbrainz.DiscoverEditionTracklist, error) {
	return fileFirst(ctx, r, func(ctx context.Context, from Editions) (*musicbrainz.DiscoverEditionTracklist, error) {
		return from.GetEditionTracklist(ctx, release)
	})
}

func fileFirst[T any](ctx context.Context, r *ReleaseReader, read func(context.Context, Editions) (*T, error)) (*T, error) {
	if r.Index != nil && r.Index.HasTracklists() {
		local, cancel := context.WithTimeout(ctx, localBudget)
		value, err := read(local, r.Index)
		cancel()
		if err == nil || ctx.Err() != nil || errors.Is(err, musicbrainz.ErrInvalidDiscoverBrowse) {
			return value, err
		}
		if !errors.Is(err, catalog.ErrNotFound) {
			r.report(err)
		}
	}
	if r.Live == nil {
		return nil, catalog.ErrUnavailable
	}
	return read(ctx, r.Live)
}

func (r *ReleaseReader) report(err error) {
	now, last := time.Now().Unix(), r.heard.Load()
	if r.Unreadable != nil && now-last >= 60 && r.heard.CompareAndSwap(last, now) {
		r.Unreadable(err)
	}
}
