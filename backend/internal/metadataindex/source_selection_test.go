package metadataindex_test

import (
	"errors"
	"strings"
	"testing"

	"github.com/openmusicplayer/backend/internal/catalog"
)

func TestSourceSelectionIsExactAndBoundToTheFeed(t *testing.T) {
	_, idx := snapshot(t, rows())
	changed := rows()
	changed[0].Title = "Another artist"
	_, next := snapshot(t, changed)
	var first string
	for offset := range 2 {
		page, err := idx.SourceSearch(t.Context(), catalog.Song, "Slow", 1, offset)
		if err != nil || len(page.Results) != 1 || page.HasMore != (offset == 0) || page.Sequence != idx.Info().Sequence {
			t.Fatalf("unexpected page: %+v, %v", page, err)
		}
		selected := page.Results[0]
		ref := selected.IndexRef
		if len(ref) != 81 || !strings.HasPrefix(ref, idx.Info().FeedSHA256+".") || ref == first || selected.CanSave || selected.SourceID != "" || selected.TrackID != 0 {
			t.Fatalf("unexpected selection: %+v", selected)
		}
		first = ref
		if _, err := idx.SourceRecord(t.Context(), catalog.Song, selected.MBID, "z"+ref[1:]); !errors.Is(err, catalog.ErrInvalid) {
			t.Fatal("malformed digest is not a stale selection", err)
		}
		item, err := idx.SourceRecord(t.Context(), catalog.Song, selected.MBID, ref)
		if err != nil || item.MBID != selected.MBID || item.Title != "Slow" || item.Version != selected.Version || len(item.SourceURLs) != 0 {
			t.Fatalf("wrong take: %+v, %v", item, err)
		}
		if _, err := next.SourceRecord(t.Context(), catalog.Song, selected.MBID, ref); !errors.Is(err, catalog.ErrChanged) {
			t.Errorf("same sequence with replacement feed: %v", err)
		}
		for _, tc := range []struct{ kind, id, ref string }{
			{catalog.Song, other, ref}, {catalog.Album, selected.MBID, ref}, {catalog.Artist, selected.MBID, ref},
			{catalog.Song, selected.MBID, ""}, {catalog.Song, selected.MBID, ref[:80]},
			{catalog.Song, selected.MBID, ref[:65] + "ffffffffffffffff"},
			{catalog.Song, selected.MBID, ref[:65] + "0000000000000001"},
		} {
			if _, err := idx.SourceRecord(t.Context(), tc.kind, tc.id, tc.ref); err == nil {
				t.Errorf("accepted %+v", tc)
			}
		}
	}
	page, err := idx.SourceSearch(t.Context(), catalog.Album, "Moon Landing", 20, 0)
	if err != nil || len(page.Results) != 1 || page.Results[0].MBID != album {
		t.Fatalf("album selection: %+v, %v", page, err)
	}
	if _, err := idx.SourceSearch(t.Context(), catalog.Artist, "Hélice", 20, 0); !errors.Is(err, catalog.ErrInvalid) {
		t.Fatal("artist cannot identify a recording or release")
	}
}
