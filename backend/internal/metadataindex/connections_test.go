package metadataindex

import (
	"bytes"
	"context"
	"errors"
	"fmt"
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
	album := catalog.Record{Identity: catalog.Identity{Kind: catalog.Album, MBID: ct.GroupID(1), Title: "Lantern", Artist: "Act"}}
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
	search := func(ctx context.Context) error {
		page, err := idx.Music(ctx, catalog.Search{Text: "lantern", Limit: 20})
		if err == nil && len(page.Results) != 1 {
			err = fmt.Errorf("found %+v", page)
		}
		return err
	}
	if err := search(ctx); err != nil {
		t.Fatal("the next search:", err)
	}

	// Searches wait their turn, and one that gives up leaves the line.
	var running []func()
	for range searchConnections {
		done, err := idx.turn(ctx)
		if err != nil {
			t.Fatal(err)
		}
		running = append(running, done)
	}
	impatient, stop := context.WithTimeout(ctx, 20*time.Millisecond)
	defer stop()
	if err := search(impatient); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatal("a search out of turn:", err)
	}
	if _, err := idx.Search(impatient, catalog.Album, "lantern", 20, 0); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatal("a search of one kind out of turn:", err)
	}
	go func() { ended <- search(ctx) }()
	running[0]()
	if err := <-ended; err != nil {
		t.Fatal("a search whose turn came:", err)
	}
	running[1]()
}

func TestARepeatedWordIsReadOnce(t *testing.T) {
	for _, tt := range []struct {
		key     string
		partial bool
		want    string
	}{
		{"the love of the", false, `"swthe" AND "swlove" AND "swof" OR "sw~thelobeofthe"*`},
		{"the love of the", true, `"swthe" AND "swlove" AND "swof" AND "swthe"* OR "sw~thelobeofthe"*`},
		{"na na na na", false, `"swna" OR "sw~nananana"*`},
	} {
		if got := match("s", tt.key, tt.partial); got != tt.want {
			t.Errorf("%q: %s, want %s", tt.key, got, tt.want)
		}
	}
}
