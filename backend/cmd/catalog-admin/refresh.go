package main

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"net/url"
	"strings"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/mbexport"
)

// One bounded catch-up from a local mirror. Only the published sequence and
// timestamp may anchor a delta; a failed read never becomes a replacement.
func refresh(ctx context.Context, repo *db.CatalogRepository, target *url.URL, source string, bootstrap bool) (db.ImportReport, error) {
	var none db.ImportReport
	dsn, ok := mbexport.ReplicaURL(source)
	if !ok {
		return none, errors.New("set SOUNDQ_MB_REPLICA_URL to an explicit read-only mirror URL")
	}
	mirror, _ := url.Parse(dsn)
	port := target.Port()
	if port == "" {
		port = "5432"
	}
	if strings.EqualFold(target.Hostname(), mirror.Hostname()) && port == mirror.Port() && target.Path == mirror.Path {
		return none, errors.New("use separate MusicBrainz and SoundQ databases")
	}
	current, err := repo.Publication(ctx)
	switch {
	case errors.Is(err, catalog.ErrUnavailable):
		if !bootstrap {
			return none, errors.New("no publication yet; verify the mirror and use refresh -bootstrap")
		}
	case err != nil:
		return none, errors.New("cannot read catalog publication; verify server migration")
	case bootstrap:
		return none, errors.New("catalog already published; use refresh for deltas or import a reviewed replacement")
	}
	replica, err := sql.Open("postgres", dsn)
	if err != nil {
		return none, errors.New("cannot open MusicBrainz mirror")
	}
	defer replica.Close()
	// Both ends are bounded streams. A refused import must release the writer
	// even when it is blocked in a database read or a full pipe.
	readCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	input, output := io.Pipe()
	done := make(chan error, 1)
	go func() {
		_, err := mbexport.ExportSince(readCtx, replica, output, current.Sequence, current.AsOf)
		_ = output.CloseWithError(err)
		done <- err
	}()
	result, writeErr := repo.Import(ctx, input, 0)
	_ = input.Close()
	cancel()
	readErr := <-done
	var invalid *mbexport.ProjectionError
	switch {
	case errors.Is(readErr, mbexport.ErrNoChanges):
		return db.ImportReport{CatalogPublication: current, Replay: true}, nil
	case errors.Is(readErr, mbexport.ErrContinuity):
		return none, mbexport.ErrContinuity
	case errors.As(readErr, &invalid):
		return none, fmt.Errorf("mirror: %s", invalid.Error())
	case readErr != nil && !errors.Is(readErr, io.ErrClosedPipe) && !errors.Is(readErr, context.Canceled):
		return none, errors.New("mirror read failed; verify the schema, connection and reader grants, then retry from the published sequence")
	case writeErr != nil:
		return none, safeImportError(writeErr)
	case readErr != nil:
		return none, errors.New("catalog refresh interrupted; inspect status before retry")
	}
	return result, nil
}
