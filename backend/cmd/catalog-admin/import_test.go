package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"strings"
	"testing"
	"testing/iotest"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
	"github.com/openmusicplayer/backend/internal/testutil/pgfixture"
)

func TestCatalogPipeRequiresExplicitPin(t *testing.T) {
	for _, flags := range [][]string{nil, {"-sha256", "x"}, {"-sha256", strings.Repeat("A", 64)}, {"-sha256", strings.Repeat("z", 64)}} {
		args := append([]string{"import", "-file", "-"}, flags...)
		err := run(t.Context(), args, func(string) string { t.Fatal("read configuration before pin"); return "" }, nil, io.Discard)
		if err == nil || !strings.Contains(err.Error(), "-sha256") {
			t.Fatalf("missing pin diagnostic: %v", err)
		}
	}
}

func TestCatalogPipePinsWholeExportBeforeCommit(t *testing.T) {
	dsn := os.Getenv("OMP_POSTGRES_TEST_DSN")
	if dsn == "" {
		t.Skip("requires disposable PostgreSQL")
	}
	peer := pgfixture.NewMigratedDatabase(t, dsn)
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	target := checkedURL(t, ctx, dsn, peer)
	env := func(k string) string {
		if k != "SOUNDQ_CATALOG_DSN" {
			t.Fatalf("unexpected dependency: %s", k)
		}
		return target
	}
	artist := catalog.Record{Identity: catalog.Identity{Kind: catalog.Artist, MBID: uuid.NewString(), Title: "Indigo"}}
	first := catalogtest.Feed(0, 51, artist)
	artist.Title = "Amber"
	next := catalogtest.Feed(51, 52, artist)
	pin := func(b []byte) string { return fmt.Sprintf("%x", sha256.Sum256(b)) }
	check := func(in io.Reader, expected string, ok, replay bool, sequence int, title string) {
		t.Helper()
		var out bytes.Buffer
		err := run(ctx, []string{"import", "-file", "-", "-sha256", expected}, env, in, &out)
		var result struct {
			Sequence int  `json:"sequence"`
			Replay   bool `json:"replay"`
		}
		if ok {
			if err != nil || json.Unmarshal(out.Bytes(), &result) != nil || result.Sequence != sequence || result.Replay != replay {
				t.Fatalf("unexpected import: %v (%v)", result, err)
			}
		} else if err == nil || out.Len() != 0 {
			t.Fatal("bad transfer accepted")
		}
		var seq int
		var name string
		if err := peer.QueryRowContext(ctx, `SELECT sequence,record->>'title' FROM catalog_publication CROSS JOIN catalog_entries WHERE mbid=$1`, artist.MBID).Scan(&seq, &name); err != nil || seq != sequence || name != title {
			t.Fatalf("published state: %d %s, want %d %s: %v", seq, name, sequence, title, err)
		}
	}
	check(iotest.OneByteReader(bytes.NewReader(first)), pin(first), true, false, 51, "Indigo")
	check(bytes.NewReader(first), pin(next), false, false, 51, "Indigo")
	check(iotest.DataErrReader(bytes.NewReader(first)), pin(first), true, true, 51, "Indigo")
	check(iotest.DataErrReader(bytes.NewReader(next)), pin(first), false, false, 51, "Indigo")
	check(io.MultiReader(bytes.NewReader(next), iotest.ErrReader(io.ErrUnexpectedEOF)), pin(next), false, false, 51, "Indigo")
	check(bytes.NewReader(next[:len(next)-1]), pin(next), false, false, 51, "Indigo")
	bad := append(bytes.Clone(next), 'x')
	check(bytes.NewReader(bad), pin(bad), false, false, 51, "Indigo")
	check(bytes.NewReader(next), pin(next), true, false, 52, "Amber")
}
