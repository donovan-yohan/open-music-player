// Command catalog-admin publishes an already verified catalog from a local
// export, or authorizes an operator-supplied full recording. It does not fetch
// music, infer rights, schedule a sync, or grant a listener membership.
package main

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/listenbrainz"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/storage"
)

const usage = "catalog-admin status | build-index -file SNAPSHOT -sha256 HEX [-tracklists FILE -tracklists-sha256 HEX] -out NEW_FILE | verify-index -file INDEX -sha256 HEX | refresh [-bootstrap] | neighbors -mbid UUID | import (-file PATH | -file - -sha256 HEX) [-replace-at SEQUENCE] | prepare -file LIST.tsv -root DIR -out NEW_DIR | publish-set -file REVIEW -sha256 HEX -rights REF -expires RFC3339 [-allow-save] | publish -file MP3 -mbid UUID -source-id UUID -sha256 HEX -rights REF -expires RFC3339 [-allow-save] | revoke -mbid UUID -source-id UUID"

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	err := run(ctx, os.Args[1:], os.Getenv, os.Stdin, os.Stdout)
	stop()
	if err != nil {
		fmt.Fprintln(os.Stderr, "catalog-admin:", err)
		os.Exit(1)
	}
}

func run(ctx context.Context, args []string, env func(string) string, in io.Reader, out io.Writer) error {
	if len(args) == 0 || args[0] == "help" || args[0] == "-h" || args[0] == "--help" {
		fmt.Fprintln(out, usage)
		fmt.Fprintln(out, radioUsage)
		return nil
	}
	var path, mbid, id, digest, rights, expiry, root, output, tracklists, tracklistsDigest string
	var replace int64
	var save, bootstrap bool
	flags := flag.NewFlagSet("catalog-admin", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	command := args[0]
	var radio radioCommand
	switch command {
	case "radio-connect", "radio-disconnect", "radio-attach", "radio-status":
		radio.flags(command, flags)
	case "build-index", "verify-index":
		flags.StringVar(&path, "file", "", "absolute path to the snapshot or index")
		flags.StringVar(&digest, "sha256", "", "independent lower-case SHA-256 of the input file")
		if command == "build-index" {
			flags.StringVar(&output, "out", "", "new metadata index, outside the serving path")
			flags.StringVar(&tracklists, "tracklists", "", "absolute path to the editions and tracks exported from the same mirror")
			flags.StringVar(&tracklistsDigest, "tracklists-sha256", "", "independent lower-case SHA-256 of the tracklists file")
		}
	case "refresh":
		flags.BoolVar(&bootstrap, "bootstrap", false, "initialize an empty catalog from a verified mirror")
	case "neighbors":
		flags.StringVar(&mbid, "mbid", "", "public recording MBID for ListenBrainz")
	case "prepare":
		flags.StringVar(&path, "file", "", "recording MBID and relative filename per line")
		flags.StringVar(&root, "root", "", "selected local inputs")
		flags.StringVar(&output, "out", "", "new private directory for review")
	case "publish", "publish-set", "revoke":
		if command != "publish-set" {
			flags.StringVar(&mbid, "mbid", "", "exact recording MBID")
			flags.StringVar(&id, "source-id", "", "unique source UUID")
		}
		if command != "revoke" {
			flags.StringVar(&path, "file", "", "operator-approved local MP3 or review")
			flags.StringVar(&digest, "sha256", "", "reviewed lower-case SHA-256 hex")
			flags.StringVar(&rights, "rights", "", "operator rights record reference, not a credential")
			flags.StringVar(&expiry, "expires", "", "exclusive RFC3339 end time")
			flags.BoolVar(&save, "allow-save", false, "permanent retention permitted for listeners")
		}
	case "import":
		flags.StringVar(&path, "file", "", "complete projection file, or - for pinned stdin")
		flags.StringVar(&digest, "sha256", "", "reviewed SHA-256 of the complete file, including its footer")
		flags.Int64Var(&replace, "replace-at", 0, "expected current sequence for snapshot replacement")
	case "status":
	default:
		return errors.New(usage)
	}
	if err := flags.Parse(args[1:]); err != nil || flags.NArg() != 0 || replace < 0 {
		return errors.New(usage)
	}
	if (command == "publish" || command == "revoke") && (!catalog.ValidID(mbid) || !catalog.ValidID(id)) {
		return errors.New(usage)
	}
	if command == "neighbors" && !catalog.ValidID(mbid) {
		return errors.New(usage)
	}
	budget := time.Minute
	if command == "prepare" || command == "publish-set" {
		budget = 4 * time.Hour
	}
	if command == "import" || command == "refresh" || command == "build-index" || command == "verify-index" {
		budget = 24 * time.Hour
	}
	ctx, cancel := context.WithTimeout(ctx, budget)
	defer cancel()
	if command == "build-index" || command == "verify-index" {
		if !validPin(digest) || tracklists != "" && !validPin(tracklistsDigest) || tracklists == "" && tracklistsDigest != "" {
			return errors.New("expected a -sha256 for each complete input file")
		}
		file, err := regularInput(path, false)
		if err != nil {
			return err
		}
		defer file.Close()
		var receipt metadataindex.Receipt
		if command == "build-index" {
			var editions io.Reader
			if tracklists != "" {
				input, err := regularInput(tracklists, false)
				if err != nil {
					return err
				}
				defer input.Close()
				editions = pinExport(input, tracklistsDigest)
			}
			receipt, err = metadataindex.BuildWithTracklists(ctx, output, pinExport(file, digest), editions)
		} else {
			receipt, err = metadataindex.Verify(ctx, path, digest)
		}
		if err != nil {
			return fmt.Errorf("%s: %w", command, err)
		}
		return json.NewEncoder(out).Encode(receipt)
	}
	var file *os.File
	var projection io.Reader
	if command == "import" && path == "-" {
		if !validPin(digest) || in == nil {
			return errors.New("stdin requires -sha256 and the reviewed lower-case SHA-256 of the full export")
		}
		if input, ok := in.(*os.File); ok {
			defer context.AfterFunc(ctx, func() { input.Close() })()
		}
		projection = pinExport(in, digest)
	} else if command == "import" || command == "publish" || command == "prepare" || command == "publish-set" {
		var err error
		file, err = regularInput(path, command == "publish")
		if err != nil {
			return err
		}
		defer file.Close()
		if command == "import" {
			projection = file
			if digest != "" {
				if !validPin(digest) {
					return errors.New("invalid export -sha256")
				}
				projection = pinExport(file, digest)
			}
		}
	}
	// No inherited libpq target or application defaults. Migrations stay on the
	// server startup path, not on an operator connection with elevated privileges.
	dsn := env("SOUNDQ_CATALOG_DSN")
	target, err := url.Parse(dsn)
	if err != nil || !(target.Scheme == "postgres" || target.Scheme == "postgresql") || target.Hostname() == "" || target.User == nil || target.User.Username() == "" || target.Path == "" || target.Path == "/" || target.Fragment != "" {
		return errors.New("set SOUNDQ_CATALOG_DSN to the explicit SoundQ PostgreSQL URL")
	}
	params, err := url.ParseQuery(target.RawQuery)
	if err != nil {
		return errors.New("invalid database URL")
	}
	for _, k := range []string{"host", "port", "hostaddr", "dbname", "user", "service"} {
		if params.Has(k) {
			return errors.New("database URL cannot override its target")
		}
	}
	raw, err := sql.Open("postgres", dsn)
	if err != nil {
		return errors.New("cannot open catalog database")
	}
	defer raw.Close()
	if raw.PingContext(ctx) != nil {
		return errors.New("catalog database unreachable")
	}
	repo := db.NewCatalogRepository(&db.DB{DB: raw})
	encoder := json.NewEncoder(out)
	switch command {
	case "radio-connect", "radio-disconnect", "radio-attach", "radio-status":
		return radio.run(ctx, &db.DB{DB: raw}, command, env, in, encoder)
	case "neighbors":
		if _, err := repo.Record(ctx, catalog.Song, mbid); err != nil {
			return errors.New("select a public recording in the current catalog")
		}
		n, err := listenbrainz.NewClient().RecordingNeighbors(ctx, mbid)
		if err != nil {
			return errors.New("ListenBrainz neighbors unavailable; prior graph unchanged")
		}
		if repo.StoreNeighbors(ctx, n) != nil {
			return errors.New("could not confirm recording neighbors")
		}
		return encoder.Encode(map[string]any{"mbid": mbid, "count": len(n.Related), "retrievedAt": n.RetrievedAt, "algorithm": catalog.RecordingAlgorithm})
	case "status":
		pub, err := repo.Publication(ctx)
		if errors.Is(err, catalog.ErrUnavailable) {
			return encoder.Encode(map[string]int{"sequence": 0})
		}
		if err != nil {
			return errors.New("cannot read catalog publication; verify server migration")
		}
		return encoder.Encode(pub)
	case "import", "refresh":
		var report db.ImportReport
		if command == "refresh" {
			report, err = refresh(ctx, repo, target, env("SOUNDQ_MB_REPLICA_URL"), bootstrap)
			if err != nil {
				return err
			}
		} else {
			report, err = repo.Import(ctx, projection, replace)
			if err != nil {
				return safeImportError(err)
			}
		}
		actual, err := repo.Publication(ctx)
		if err != nil || actual.Sequence != report.Sequence || !actual.AsOf.Equal(report.AsOf) || actual.Digest != report.Digest {
			return errors.New("could not confirm publication; inspect status before retry")
		}
		return encoder.Encode(report)
	case "revoke":
		if err := repo.Revoke(ctx, mbid, id); err != nil {
			return errors.New("could not revoke exact catalog grant")
		}
		return encoder.Encode(map[string]any{"sourceId": id, "mbid": mbid, "revoked": true})
	case "prepare":
		return prepareShelf(ctx, repo, file, root, output, encoder)
	case "publish", "publish-set":
		end, err := time.Parse(time.RFC3339, expiry)
		if err != nil || !end.After(time.Now()) || strings.TrimSpace(rights) == "" || len(digest) != 64 {
			return errors.New(usage)
		}
		if command == "publish-set" {
			return publishShelf(ctx, repo, file, digest, rights, end, save, env, encoder)
		}
		data, err := io.ReadAll(io.LimitReader(file, catalog.MaxSongBytes+1))
		if err != nil {
			return errors.New("cannot read approved local audio")
		}
		sha := "sha256:" + digest
		rate, frames, err := catalog.Inspect(data, sha)
		if err != nil {
			return errors.New("reviewed SHA-256, stereo gapless MP3 or full length check failed")
		}
		objects, err := storageFromEnv(env)
		if err != nil {
			return err
		}
		a := catalog.Audio{SourceID: id, RecordingID: mbid, Key: storage.NewCatalogKey(), SHA256: sha, Rate: rate, Frames: frames, Size: int64(len(data)), CanSave: save, Expires: end.UTC().Truncate(time.Microsecond)}
		fresh, err := publishAudio(ctx, repo, objects, a, data, rights)
		if err != nil {
			return err
		}
		return encoder.Encode(map[string]any{"sourceId": a.SourceID, "mbid": a.RecordingID, "canSave": a.CanSave, "expires": a.Expires, "created": fresh})
	}
	return errors.New(usage)
}

func publishAudio(ctx context.Context, repo *db.CatalogRepository, objects *storage.Client, reviewed catalog.Audio, data []byte, rights string) (bool, error) {
	a, fresh, err := repo.ReserveAudio(ctx, reviewed, rights)
	if err != nil {
		return false, errors.New("unable to reserve recording; check the catalog, duration and unchanged review fields")
	}
	if fresh && objects.PutCatalogObject(ctx, a.Key, data) != nil {
		return false, errors.New("object write unconfirmed; rerun with identical fields to reconcile, not a new source ID")
	}
	if err := repo.ActivateAudio(ctx, a, objects); err != nil {
		if !fresh && objects.VerifyCatalogObjectAbsent(ctx, a.Key) && repo.PendingAudio(ctx, a) {
			return false, errors.New("reserved object absent; after confirming no upload is in flight, revoke this pending source and publish with a new source ID")
		}
		return false, errors.New("grant not confirmed; check readback and reconcile the existing source ID")
	}
	return fresh, nil
}

func regularInput(path string, audio bool) (*os.File, error) {
	invalid := errors.New("use a regular local input file within bounds")
	if path == "" || !filepath.IsAbs(path) || path != filepath.Clean(path) {
		return nil, invalid
	}
	before, err := os.Lstat(path)
	if err != nil || !before.Mode().IsRegular() || before.Size() < 1 || audio && before.Size() > catalog.MaxSongBytes {
		return nil, invalid
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, invalid
	}
	after, err := f.Stat()
	if err != nil || !os.SameFile(before, after) || !after.Mode().IsRegular() {
		f.Close()
		return nil, invalid
	}
	return f, nil
}

func storageFromEnv(env func(string) string) (*storage.Client, error) {
	secure, err := strconv.ParseBool(env("MINIO_USE_SSL"))
	cfg := &storage.Config{Endpoint: env("MINIO_ENDPOINT"), Region: env("MINIO_REGION"), AccessKey: env("MINIO_ACCESS_KEY"), SecretKey: env("MINIO_SECRET_KEY"), Bucket: env("MINIO_BUCKET"), UseSSL: secure}
	if err != nil || cfg.Endpoint == "" || cfg.AccessKey == "" || cfg.SecretKey == "" || cfg.Bucket == "" {
		return nil, errors.New("set explicit MINIO_ENDPOINT, MINIO_BUCKET, MINIO_ACCESS_KEY, MINIO_SECRET_KEY and MINIO_USE_SSL")
	}
	client, err := storage.New(cfg)
	if err != nil {
		return nil, errors.New("invalid catalog object store")
	}
	return client, nil
}

// Never print an input row, DSN, object name or raw driver error.
func safeImportError(err error) error {
	for _, fragment := range []string{"catalog base mismatch", "refusing an older catalog revision", "same catalog sequence", "digest mismatch", "invalid catalog publication header", "invalid catalog row", "missing, truncated or oversized catalog line", "one final row per identity"} {
		if strings.Contains(err.Error(), fragment) {
			return fmt.Errorf("%s; check the complete export and status", fragment)
		}
	}
	return errors.New("catalog import not confirmed; inspect status and database health before retry")
}
