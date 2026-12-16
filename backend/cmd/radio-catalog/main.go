// Command radio-catalog builds a local snapshot from an operator-approved
// public list. Only recording MBIDs and their public ISRCs leave this process.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"time"

	"github.com/openmusicplayer/backend/internal/musicbrainz"
	"github.com/openmusicplayer/backend/internal/reccobeats"
)

func main() {
	in := flag.String("in", "", `approved public JSON array (1-50): [{"mbid":"...","title":"...","artist":"...","durationMs":281933}]`)
	out := flag.String("out", "", "local snapshot path (replaced atomically on success)")
	flag.Parse()
	if *in == "" || *out == "" || flag.NArg() != 0 {
		flag.Usage()
		os.Exit(2)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Minute)
	n, err := run(ctx, *in, *out, musicbrainz.NewClient(nil), nil)
	cancel()
	if err != nil {
		fmt.Fprintln(os.Stderr, "radio-catalog:", err)
		os.Exit(1)
	}
	fmt.Printf("Recording profiles published: %d\n", n)
}

func run(ctx context.Context, in, out string, mb *musicbrainz.Client, rt http.RoundTripper) (int, error) {
	rows, err := reccobeats.ReadList(in)
	if err != nil {
		return 0, fmt.Errorf("read approved list: %w", err)
	}
	input, err := os.Stat(in)
	if err != nil {
		return 0, fmt.Errorf("stat approved list: %w", err)
	}
	if dest, err := os.Stat(out); err == nil {
		if !dest.Mode().IsRegular() || os.SameFile(input, dest) {
			return 0, errors.New("choose a separate snapshot file")
		}
	} else if !os.IsNotExist(err) {
		return 0, fmt.Errorf("stat destination: %w", err)
	}
	var codes []string
	owners := make(map[string][]int)
	entries := make([]reccobeats.Entry, len(rows))
	for i, r := range rows {
		entries[i].Recording = r
		isrcs, err := mb.PlayAlongISRCs(ctx, r.MBID)
		if err != nil {
			return 0, fmt.Errorf("MusicBrainz row %d: %w", i+1, err)
		}
		for _, code := range isrcs {
			if owners[code] == nil {
				codes = append(codes, code)
			}
			owners[code] = append(owners[code], i)
		}
		if len(codes) > 100 {
			return 0, errors.New("more than 100 ISRCs; shorten the list")
		}
	}
	provider := client{http: &http.Client{
		Transport:     rt,
		Timeout:       10 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}}
	for batch := range slices.Chunk(codes, 10) {
		if err := provider.collect(ctx, batch, owners, entries); err != nil {
			return 0, fmt.Errorf("collect recording profiles: %w", err)
		}
	}
	var matched []reccobeats.Entry
	for _, e := range entries {
		if _, ok := e.Consensus(); ok {
			matched = append(matched, e)
		}
	}
	if len(matched) == 0 {
		return 0, errors.New("no unambiguous profiles; snapshot unchanged")
	}
	if err := publish(ctx, out, matched); err != nil {
		return 0, fmt.Errorf("publish snapshot: %w", err)
	}
	return len(matched), nil
}

func publish(ctx context.Context, path string, matched []reccobeats.Entry) error {
	f, err := os.CreateTemp(filepath.Dir(path), ".radio-*")
	if err != nil {
		return fmt.Errorf("create temporary snapshot: %w", err)
	}
	defer os.Remove(f.Name())
	err = json.NewEncoder(f).Encode(matched)
	closeErr := f.Close()
	if err != nil {
		return fmt.Errorf("encode snapshot: %w", err)
	}
	if closeErr != nil {
		return fmt.Errorf("close snapshot: %w", closeErr)
	}
	if _, err := reccobeats.Load(f.Name()); err != nil {
		return fmt.Errorf("verify snapshot: %w", err)
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := os.Rename(f.Name(), path); err != nil {
		return fmt.Errorf("replace snapshot: %w", err)
	}
	return nil
}
