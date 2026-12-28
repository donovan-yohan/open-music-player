package db

import (
	"bytes"
	"errors"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
)

func TestCatalogPublicationContinuity(t *testing.T) {
	database, ctx := newGuardedTestDB(t, "set OMP_POSTGRES_TEST_DSN for catalog tests", `TRUNCATE catalog_publication,catalog_entries CASCADE`)
	repo := NewCatalogRepository(database)
	if _, err := repo.Publication(ctx); !errors.Is(err, catalog.ErrUnavailable) {
		t.Fatalf("empty mirror: %v", err)
	}
	one := catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: uuid.NewString(), Title: "Studio"}}
	two := catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, MBID: uuid.NewString(), Title: "Artist"}}
	initial := catalogtest.Feed(0, 11, one, two)
	report, err := repo.Import(ctx, bytes.NewReader(initial), 0)
	if err != nil || report.Changed != 2 || report.Replay {
		t.Fatalf("snapshot: %+v %v", report, err)
	}
	report, err = repo.Import(ctx, bytes.NewReader(initial), 0)
	if err != nil || !report.Replay || report.Changed != 0 {
		t.Fatalf("retry: %+v %v", report, err)
	}
	old := one
	one.Title = "Live"
	for name, feed := range map[string][]byte{
		"altered replay": catalogtest.Feed(0, 11, one), "older": catalogtest.Feed(0, 8, one), "gap": catalogtest.Feed(12, 13, one),
		"duplicate": catalogtest.Feed(11, 12, one, old), "replace without proof": catalogtest.Feed(0, 12, one),
		"truncated": bytes.TrimSuffix(catalogtest.Feed(11, 12, one), []byte("\n")),
	} {
		if _, err := repo.Import(ctx, bytes.NewReader(feed), 0); err == nil {
			t.Errorf("accepted %s", name)
		}
		p, err := repo.Publication(ctx)
		if err != nil || p.Sequence != 11 || report.Digest != p.Digest {
			t.Fatalf("publication damaged by %s: %+v %v", name, p, err)
		}
		var title string
		if err = database.QueryRow(`SELECT record->>'title' FROM catalog_entries WHERE mbid=$1`, one.MBID).Scan(&title); err != nil || title != "Studio" {
			t.Fatalf("row damaged by %s: %q %v", name, title, err)
		}
	}
	two.Deleted = true
	two.Title = ""
	delta := catalogtest.Feed(11, 15, two, one)
	report, err = repo.Import(ctx, bytes.NewReader(delta), 0)
	if err != nil || report.Changed != 1 || report.Removed != 1 || report.Sequence != 15 {
		t.Fatalf("delta: %+v %v", report, err)
	}
	if report, err = repo.Import(ctx, bytes.NewReader(delta), 0); err != nil || !report.Replay {
		t.Fatalf("delta retry: %+v %v", report, err)
	}
	if report, err = repo.Import(ctx, bytes.NewReader(catalogtest.Feed(15, 16)), 0); err != nil || report.Rows != 0 || report.Sequence != 16 {
		t.Fatalf("no-op delta: %+v %v", report, err)
	}
	// A reviewed replacement after ordered deltas still must move forward.
	for _, seq := range []int64{15, 16} {
		if _, err := repo.Import(ctx, bytes.NewReader(catalogtest.Feed(0, seq, one)), 16); err == nil {
			t.Fatalf("accepted historical replacement %d", seq)
		}
		if current, err := repo.Publication(ctx); err != nil || current.Sequence != 16 || current.Digest != report.Digest {
			t.Fatalf("replacement %d moved watermark: %+v, %v", seq, current, err)
		}
	}
	two.Deleted = false
	two.Title = "New name"
	if report, err = repo.Import(ctx, bytes.NewReader(catalogtest.Feed(0, 18, two)), 16); err != nil || report.Removed != 1 || report.Changed != 1 {
		t.Fatalf("replacement: %+v %v", report, err)
	}
	if err := database.Migrate(); err != nil {
		t.Fatal(err)
	}
	if p, err := repo.Publication(ctx); err != nil || p.Sequence != 18 {
		t.Fatal("startup must not reset the catalog", p, err)
	}
}
