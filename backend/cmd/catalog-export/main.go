// Command catalog-export streams public metadata from a MusicBrainz mirror.
package main

import (
	"context"
	"database/sql"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"syscall"
	"time"

	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/mbexport"
)

func main() { os.Exit(run()) }

func run() int {
	snapshot := flag.Bool("snapshot", false, "export the full catalog")
	tracklists := flag.Bool("tracklists", false, "export every edition with its ordered tracks, for catalog-admin build-index")
	base := flag.String("from", "", "last published sequence (export all newer packets)")
	path := flag.String("out", "-", "atomically replace this file on success, or - for stdout")
	timeout := flag.Duration("timeout", 12*time.Hour, "positive deadline for the replica read")
	flag.Usage = func() {
		fmt.Fprintln(os.Stderr, "Usage: catalog-export (-snapshot | -from SEQUENCE | -tracklists) [-out FILE] [-timeout DURATION]\nSet SOUNDQ_MB_REPLICA_URL to a read-only PostgreSQL URL.")
		flag.PrintDefaults()
	}
	flag.Parse()
	var from int64
	var err error
	if *base != "" {
		from, err = strconv.ParseInt(*base, 10, 32)
	}
	modes := 0
	for _, chosen := range []bool{*snapshot, *tracklists, *base != ""} {
		if chosen {
			modes++
		}
	}
	if flag.NArg() != 0 || modes != 1 || err != nil || (*base != "" && from <= 0) || *timeout <= 0 || *path == "" {
		flag.Usage()
		return 2
	}
	dsn, ok := mbexport.ReplicaURL(os.Getenv("SOUNDQ_MB_REPLICA_URL"))
	if !ok {
		fmt.Fprintln(os.Stderr, "SOUNDQ_MB_REPLICA_URL must explicitly identify the replica host, port, user and database")
		return 2
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	ctx, cancel := context.WithTimeout(ctx, *timeout)
	defer cancel()
	db, err := sql.Open("postgres", dsn)
	if err != nil {
		fmt.Fprintln(os.Stderr, "cannot open MusicBrainz replica")
		return 1
	}
	defer db.Close()
	read := func(w io.Writer) (mbexport.Stats, error) { return mbexport.Export(ctx, db, w, from) }
	if *tracklists {
		read = func(w io.Writer) (mbexport.Stats, error) { return mbexport.ExportTracklists(ctx, db, w) }
	}
	stats, err := export(ctx, *path, read)
	if err == nil {
		fmt.Fprintf(os.Stderr, "sequence=%d rows=%d limited=%d\n", stats.Sequence, stats.Count, stats.Limited)
		return 0
	}
	// Never print a driver error, a connection string, or source row contents.
	var pg *pq.Error
	var invalid *mbexport.ProjectionError
	switch {
	case errors.Is(err, mbexport.ErrNoChanges):
		fmt.Fprintln(os.Stderr, mbexport.ErrNoChanges)
		return 3
	case ctx.Err() != nil:
		fmt.Fprintln(os.Stderr, ctx.Err())
	case errors.Is(err, mbexport.ErrContinuity):
		fmt.Fprintln(os.Stderr, mbexport.ErrContinuity)
	case errors.As(err, &invalid):
		fmt.Fprintln(os.Stderr, invalid)
	case errors.As(err, &pg):
		fmt.Fprintln(os.Stderr, "replica error, SQLSTATE", pg.Code)
	default:
		fmt.Fprintln(os.Stderr, "export failed; check replica access, schema 31 watermark, row limits and output")
	}
	return 1
}

func export(ctx context.Context, path string, read func(io.Writer) (mbexport.Stats, error)) (mbexport.Stats, error) {
	if path == "-" {
		return read(os.Stdout)
	}
	f, err := os.CreateTemp(filepath.Dir(path), ".catalog-export-*")
	if err != nil {
		return mbexport.Stats{}, err
	}
	defer os.Remove(f.Name())
	stats, err := read(f)
	if err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err == nil {
		err = ctx.Err()
	}
	if err == nil {
		err = os.Rename(f.Name(), path)
	}
	return stats, err
}
