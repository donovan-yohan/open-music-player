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
	"time"

	"github.com/openmusicplayer/backend/internal/musicbrainz"
	"github.com/openmusicplayer/backend/internal/radioenrichment"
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
		return 0, err
	}
	input, err := os.Stat(in)
	if err != nil {
		return 0, err
	}
	if dest, err := os.Stat(out); err == nil {
		if !dest.Mode().IsRegular() || os.SameFile(input, dest) {
			return 0, errors.New("choose a separate snapshot file")
		}
	} else if !os.IsNotExist(err) {
		return 0, err
	}
	matched, err := radioenrichment.Import(ctx, mb, rt, rows)
	if err != nil {
		return 0, err
	}
	if len(matched) == 0 {
		return 0, errors.New("no unambiguous profiles; snapshot unchanged")
	}
	if err := publish(ctx, out, matched); err != nil {
		return 0, err
	}
	return len(matched), nil
}

func publish(ctx context.Context, path string, matched []reccobeats.Entry) error {
	f, err := os.CreateTemp(filepath.Dir(path), ".radio-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	err = json.NewEncoder(f).Encode(matched)
	closeErr := f.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	if _, err := reccobeats.Load(f.Name()); err != nil {
		return err
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	return os.Rename(f.Name(), path)
}
