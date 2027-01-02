package metadataindex

import (
	"bytes"
	"context"
	"errors"
	"path/filepath"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	ct "github.com/openmusicplayer/backend/internal/catalog/catalogtest"
)

// endless stands in for a search of very common words.
const endless = `WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n) SELECT count(*) FROM n`

func TestSlowSearchesDontHoldUpReleasePages(t *testing.T) {
	path := filepath.Join(t.TempDir(), "music.sqlite")
	rows := ct.Exported(ct.ReleaseGroup(1, "EP", ct.Edition(1, "2026-02-13", "XW", ct.Disc(1, "CD", ct.Track(1, 1, nil)))))
	album := catalog.Record{Identity: catalog.Identity{Kind: catalog.Album, MBID: ct.GroupID(1), Title: "Harbour", Artist: "Act"}}
	if _, err := BuildWithTracklists(t.Context(), path, bytes.NewReader(ct.Feed(0, 8, album)), bytes.NewReader(ct.Tracklists(8, rows...))); err != nil {
		t.Fatal(err)
	}
	idx, err := Open(t.Context(), path)
	if err != nil {
		t.Fatal(err)
	}
	defer idx.Close()

	abandoned, abandon := context.WithCancel(t.Context())
	defer abandon()
	ended := make(chan error, 8)
	for range cap(ended) {
		go func() {
			var n int
			ended <- idx.db.QueryRowContext(abandoned, endless).Scan(&n)
		}()
	}
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	for idx.db.Stats().InUse < searchConnections {
		if ctx.Err() != nil {
			t.Fatal("the searches never started")
		}
		time.Sleep(time.Millisecond)
	}
	if list, err := idx.GetEditionTracklist(ctx, uuid.MustParse(ct.EditionID(1))); err != nil || len(list.Tracks) != 1 {
		t.Fatalf("a release page behind slow searches: %+v, %v", list, err)
	}
	if idx.db.Stats().OpenConnections > searchConnections {
		t.Fatal("more connections than the server has room for")
	}

	// Nobody waits for these any more, so the next search gets a connection.
	abandon()
	for range cap(ended) {
		select {
		case err := <-ended:
			if !errors.Is(err, context.Canceled) {
				t.Fatal("an abandoned search:", err)
			}
		case <-ctx.Done():
			t.Fatal("an abandoned search is still running")
		}
	}
	if page, err := idx.Music(ctx, catalog.Search{Text: "harbour", Limit: 20}); err != nil || len(page.Results) != 1 {
		t.Fatalf("the next search: %+v, %v", page, err)
	}
}
