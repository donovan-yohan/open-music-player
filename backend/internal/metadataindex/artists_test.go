package metadataindex_test

import (
	"context"
	"errors"
	"testing"

	"github.com/openmusicplayer/backend/internal/catalog"
)

func TestArtistPostings(t *testing.T) {
	data := rows()
	_, idx := snapshot(t, data)
	ctx := t.Context()
	for _, name := range []string{"Hélice", "Paper Sun", "ひかり", "Hélic", "", `" OR *`} {
		if _, ok, err := idx.UniqueArtist(ctx, name); err != nil || ok {
			t.Fatalf("matched ambiguous, noncanonical or partial name %q: %v", name, err)
		}
	}
	data[1].Title = "Hélice Band"
	_, one := snapshot(t, data)
	if r, ok, err := one.UniqueArtist(ctx, "HÉLICE"); err != nil || !ok || r.MBID != artist {
		t.Fatal(r, ok, err)
	}
	selected := idx.Selections()
	for _, step := range []struct {
		id    string
		limit int
		want  string
	}{{other, 1, live}, {artist, 2, song}} {
		hits, err := selected.RecordingsByArtist(ctx, step.id, step.limit)
		if err != nil || len(hits) != 1 || hits[0].MBID != step.want || hits[0].Kind != catalog.Song {
			t.Fatal(hits, err)
		}
		if _, err := selected.Reference(step.want); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := idx.Selections().Reference(song); err == nil {
		t.Fatal("another lookup inherited a previous selection")
	}
	for _, n := range []int{0, 501} {
		if _, err := selected.RecordingsByArtist(ctx, artist, n); !errors.Is(err, catalog.ErrInvalid) {
			t.Fatal(err)
		}
	}
	if _, err := selected.RecordingsByArtist(ctx, "not an ID", 1); !errors.Is(err, catalog.ErrInvalid) {
		t.Fatal(err)
	}
	stopped, cancel := context.WithCancel(ctx)
	cancel()
	if _, _, err := idx.UniqueArtist(stopped, "Hélice"); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
}
