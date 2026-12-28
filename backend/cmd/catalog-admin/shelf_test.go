package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/catalog/catalogtest"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/testutil/pgfixture"
)

func TestShelfReviewHasNoGrantsAndPinsEveryCopy(t *testing.T) {
	dsn := os.Getenv("OMP_POSTGRES_TEST_DSN")
	if dsn == "" {
		t.Skip("requires an explicitly disposable database")
	}
	peer := pgfixture.NewMigratedDatabase(t, dsn)
	ctx, cancel := context.WithTimeout(t.Context(), 40*time.Second)
	defer cancel()
	target := checkedURL(t, ctx, dsn, peer)
	storeReads := 0
	env := func(key string) string {
		if key == "SOUNDQ_CATALOG_DSN" {
			return target
		}
		if strings.HasPrefix(key, "MINIO_") {
			storeReads++
		}
		return ""
	}
	records := []catalog.Record{}
	for _, name := range []string{"Glass", "Ember"} {
		records = append(records, catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: uuid.NewString(), Artist: "Lamp Test", Title: name, DurationMS: 7000}})
	}
	repo := db.NewCatalogRepository(peer)
	if _, err := repo.Import(ctx, bytes.NewReader(catalogtest.Feed(0, 22, records...)), 0); err != nil {
		t.Fatal(err)
	}
	base := t.TempDir()
	root := filepath.Join(base, "selected")
	list := filepath.Join(base, "approved.tsv")
	if err := os.Mkdir(root, 0700); err != nil {
		t.Fatal(err)
	}
	write := func(file string, b []byte) {
		t.Helper()
		if err := os.WriteFile(file, b, 0600); err != nil {
			t.Fatal(err)
		}
	}
	silence := catalogtest.Silence(7)
	write(filepath.Join(root, "one.mp3"), silence)
	write(filepath.Join(root, "two.mp3"), silence)
	write(filepath.Join(root, "short.mp3"), catalogtest.Silence(4))
	write(filepath.Join(base, "outside.mp3"), silence)
	if err := os.Symlink(filepath.Join(base, "outside.mp3"), filepath.Join(root, "alias.mp3")); err != nil {
		t.Fatal(err)
	}
	stage := func(folder, selection string) (string, error) {
		write(list, []byte(selection))
		var result bytes.Buffer
		err := run(ctx, []string{"prepare", "-file", list, "-root", root, "-out", folder}, env, nil, &result)
		if err != nil {
			return "", err
		}
		var receipt struct {
			Rows   int
			SHA256 string
		}
		if json.Unmarshal(result.Bytes(), &receipt) != nil || receipt.Rows != 2 {
			t.Fatalf("bad review receipt: %s", result.Bytes())
		}
		return receipt.SHA256, nil
	}
	line := records[0].MBID + "\tone.mp3\n"
	for i, bad := range []string{"../outside.mp3", "/absolute.mp3", "alias.mp3", "short.mp3", "one.mp3", "https://invalid.example/audio.mp3", "one.mp3\tanything"} {
		folder := filepath.Join(base, fmt.Sprintf("negative-%d", i))
		if _, err := stage(folder, line+records[1].MBID+"\t"+bad+"\n"); err == nil {
			t.Fatalf("allowed %d", i)
		}
		if _, err := os.Stat(filepath.Join(folder, "review.ndjson")); !os.IsNotExist(err) {
			t.Fatalf("partial batch %d admitted", i)
		}
	}
	folder := filepath.Join(base, "positive")
	listData := line + records[1].MBID + "\ttwo.mp3\n"
	digest, err := stage(folder, listData)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := stage(folder, listData); err == nil {
		t.Fatal("replaced an existing review")
	}
	file := filepath.Join(folder, "review.ndjson")
	read := func(name string) []byte {
		t.Helper()
		b, err := os.ReadFile(name)
		if err != nil {
			t.Fatal(err)
		}
		return b
	}
	contents := read(file)
	if fmt.Sprintf("%x", sha256.Sum256(contents)) != digest {
		t.Fatal("review digest")
	}
	lines := bytes.Split(bytes.TrimSuffix(contents, []byte("\n")), []byte("\n"))
	if len(lines) != 2 {
		t.Fatal("review extent")
	}
	var last string
	for i, line := range lines {
		var row struct{ MBID, Title, Artist, SourceID, SHA256 string }
		if json.Unmarshal(line, &row) != nil || row.MBID != records[i].MBID || row.Title != records[i].Title || row.Artist != "Lamp Test" || !catalog.ValidID(row.SourceID) || row.SHA256 != fmt.Sprintf("%x", sha256.Sum256(silence)) {
			t.Fatalf("wrong row %d", i)
		}
		last = filepath.Join(folder, row.SourceID+".mp3")
		if !bytes.Equal(read(last), silence) {
			t.Fatal("converted an already admitted copy")
		}
	}
	approve := func(hash string) error {
		return run(ctx, []string{"publish-set", "-file", file, "-sha256", hash, "-rights", "synthetic-silence", "-expires", time.Now().Add(time.Hour).UTC().Format(time.RFC3339)}, env, nil, io.Discard)
	}
	if approve(strings.Repeat("0", 64)) == nil {
		t.Fatal("wrong envelope accepted")
	}
	write(last, catalogtest.Silence(8))
	if approve(digest) == nil {
		t.Fatal("changed final audio accepted")
	}
	write(last, silence)
	records[1].Version = "live"
	if _, err = repo.Import(ctx, bytes.NewReader(catalogtest.Feed(22, 23, records[1])), 0); err != nil {
		t.Fatal(err)
	}
	if approve(digest) == nil {
		t.Fatal("identity drift accepted")
	}
	var count int
	if err = peer.QueryRowContext(ctx, "SELECT (SELECT COUNT(*) FROM catalog_grants)+(SELECT COUNT(*) FROM tracks)+(SELECT COUNT(*) FROM user_library)").Scan(&count); err != nil || count != 0 || storeReads != 0 {
		t.Fatal("wrote before complete review", err, count, storeReads)
	}
}
