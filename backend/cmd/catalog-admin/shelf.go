package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/storage"
)

// A review is private operator data, not part of the public catalog.
// Keep one small, explicit batch in memory and at most one recording at a time.
const maxReviewRows = 200
const maxInput = 256 << 20

type reviewRow struct {
	Recording  string `json:"mbid"`
	Title      string `json:"title"`
	Artist     string `json:"artist"`
	Version    string `json:"version"`
	DurationMS int    `json:"durationMs"`
	Original   string `json:"original"`
	SourceID   string `json:"sourceId"`
	SHA256     string `json:"sha256"`
}

func reviewIdentity(ctx context.Context, repo *db.CatalogRepository, mbid string) (reviewRow, error) {
	r, err := repo.Record(ctx, catalog.Song, mbid)
	if err != nil || r.DurationMS <= 0 || r.DurationMS > 600000 {
		return reviewRow{}, errors.New("recording missing or duration unsupported")
	}
	return reviewRow{Recording: mbid, Title: r.Title, Artist: r.Artist, Version: r.Version, DurationMS: r.DurationMS}, nil
}

func reviewLines(file *os.File) ([]byte, [][]byte, error) {
	const limit = 4 << 20
	data, err := io.ReadAll(io.LimitReader(file, limit+1))
	if err != nil || len(data) > limit || !utf8.Valid(data) || !bytes.HasSuffix(data, []byte("\n")) || bytes.Count(data, []byte("\n")) > maxReviewRows {
		return nil, nil, errors.New("use 1 to 200 complete UTF-8 lines with LF endings, up to 4 MiB")
	}
	return data, bytes.Split(data[:len(data)-1], []byte("\n")), nil
}

func localName(name string) bool {
	return fs.ValidPath(name) && name != "." && len(name) <= 2048 && !strings.ContainsAny(name, `:\`) && !strings.ContainsFunc(name, unicode.IsControl)
}

func selectedInput(root *os.Root, name string, limit int64) (*os.File, error) {
	invalid := errors.New("expected a regular file within the selected directory and size limit")
	if !localName(name) {
		return nil, invalid
	}
	st, err := root.Lstat(name)
	if err != nil || !st.Mode().IsRegular() || st.Size() < 1 || st.Size() > limit {
		return nil, invalid
	}
	f, err := root.Open(name)
	if err != nil {
		return nil, invalid
	}
	after, err := f.Stat()
	if err != nil || !os.SameFile(st, after) || after.Size() != st.Size() {
		f.Close()
		return nil, invalid
	}
	return f, nil
}

func inspectSong(b []byte, row reviewRow) (catalog.Audio, error) {
	sha := "sha256:" + row.SHA256
	rate, frames, err := catalog.Inspect(b, sha)
	if err != nil {
		return catalog.Audio{}, errors.New("not the reviewed full stereo MP3")
	}
	delta := int64(row.DurationMS)*int64(rate) - int64(frames)*1000
	tolerance := int64(min(row.DurationMS/50, 2000)) * int64(rate)
	if delta > tolerance || delta < -tolerance {
		return catalog.Audio{}, errors.New("length differs from the recording")
	}
	return catalog.Audio{SourceID: row.SourceID, RecordingID: row.Recording, SHA256: sha, Rate: rate, Frames: frames, Size: int64(len(b))}, nil
}

func readSong(folder *os.Root, row reviewRow) ([]byte, error) {
	f, err := selectedInput(folder, row.SourceID+".mp3", catalog.MaxSongBytes)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	b, err := io.ReadAll(io.LimitReader(f, catalog.MaxSongBytes+1))
	if err != nil || len(b) > catalog.MaxSongBytes {
		return nil, errors.New("prepared copy unavailable")
	}
	return b, nil
}

// Force the format and pipe the selected file. No input URLs, playlists,
// attachments or inherited database and storage credentials go to FFmpeg.
func render(ctx context.Context, root, folder *os.Root, row reviewRow) (reviewRow, error) {
	format := map[string]string{".mp3": "mp3", ".flac": "flac", ".wav": "wav", ".ogg": "ogg", ".opus": "ogg", ".aiff": "aiff"}[strings.ToLower(filepath.Ext(row.Original))]
	if format == "" {
		return row, errors.New("unsupported audio format")
	}
	in, err := selectedInput(root, row.Original, maxInput)
	if err != nil {
		return row, err
	}
	defer in.Close()
	output := row.SourceID + ".mp3"
	if format == "mp3" {
		b, err := io.ReadAll(io.LimitReader(in, catalog.MaxSongBytes+1))
		if err != nil {
			return row, errors.New("original read failed")
		}
		row.SHA256 = fmt.Sprintf("%x", sha256.Sum256(b))
		if _, _, err := catalog.Inspect(b, "sha256:"+row.SHA256); err == nil {
			if _, err = inspectSong(b, row); err != nil {
				return row, err
			}
			return row, writeNew(folder, output, b)
		}
		if _, err = in.Seek(0, io.SeekStart); err != nil {
			return row, errors.New("could not read original")
		}
	}
	// The output has to be seekable for the gapless frame count. A temporary
	// file is not an approval. Both length caps exceed the admission ceiling,
	// so a capped conversion can never be mistaken for a playable full track.
	bitrate := "128k"
	if row.DurationMS <= 300000 {
		bitrate = "256k"
	} else if row.DurationMS <= 400000 {
		bitrate = "192k"
	}
	c, cancel := context.WithTimeout(ctx, 90*time.Second)
	defer cancel()
	cmd := exec.CommandContext(c, "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-xerror", "-n",
		"-protocol_whitelist", "pipe", "-f", format, "-i", "pipe:0", "-map", "0:a:0", "-map_metadata", "-1", "-map_chapters", "-1",
		"-vn", "-sn", "-dn", "-t", "601", "-fs", "10010000", "-ac", "2", "-ar", "48000", "-c:a", "libmp3lame", "-b:a", bitrate, "-id3v2_version", "0", "-write_xing", "1", "-f", "mp3", output)
	cmd.Stdin = io.LimitReader(in, maxInput+1)
	cmd.Dir = folder.Name()
	cmd.Env = []string{"PATH=" + os.Getenv("PATH"), "LC_ALL=C"}
	if err := cmd.Run(); err != nil {
		return row, errors.New("local conversion failed; check file and ffmpeg with libmp3lame")
	}
	b, err := readSong(folder, row)
	if err != nil {
		return row, err
	}
	row.SHA256 = fmt.Sprintf("%x", sha256.Sum256(b))
	_, err = inspectSong(b, row)
	return row, err
}

func writeNew(dir *os.Root, name string, b []byte) error {
	f, err := dir.OpenFile(name, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err == nil {
		_, err = f.Write(b)
		if err == nil {
			err = f.Sync()
		}
		if closeErr := f.Close(); err == nil {
			err = closeErr
		}
	}
	if err != nil {
		return errors.New("could not write new review file")
	}
	return nil
}

func prepareShelf(ctx context.Context, repo *db.CatalogRepository, file *os.File, root, out string, enc *json.Encoder) error {
	if !filepath.IsAbs(root) || !filepath.IsAbs(out) || filepath.Clean(root) != root || filepath.Clean(out) != out {
		return errors.New("use absolute root and new private output directory")
	}
	_, lines, err := reviewLines(file)
	if err != nil {
		return err
	}
	selected, err := os.OpenRoot(root)
	if err != nil {
		return errors.New("selected root unavailable")
	}
	defer selected.Close()
	if os.Mkdir(out, 0700) != nil {
		return errors.New("choose a new empty review directory; the parent must exist")
	}
	folder, err := os.OpenRoot(out)
	if err != nil {
		return errors.New("review directory unavailable")
	}
	defer folder.Close()
	var result bytes.Buffer
	seen := map[string]bool{}
	for i, line := range lines {
		id, name, ok := strings.Cut(string(line), "\t")
		if !ok || !catalog.ValidID(id) || !localName(name) || seen[name] {
			return fmt.Errorf("line %d: need one recording MBID and a distinct local path, tab-separated", i+1)
		}
		seen[name] = true
		row, err := reviewIdentity(ctx, repo, id)
		if err != nil {
			return fmt.Errorf("line %d: %w", i+1, err)
		}
		row.Original, row.SourceID = name, uuid.NewString()
		row, err = render(ctx, selected, folder, row)
		if err != nil {
			return fmt.Errorf("line %d: %w", i+1, err)
		}
		if err = json.NewEncoder(&result).Encode(row); err != nil {
			return errors.New("could not encode review")
		}
	}
	if result.Len() > 4<<20 {
		return errors.New("review too large; use a smaller batch")
	}
	if err := writeNew(folder, "review.partial", result.Bytes()); err != nil {
		return err
	}
	if err := folder.Rename("review.partial", "review.ndjson"); err != nil {
		return errors.New("incomplete review")
	}
	return enc.Encode(map[string]any{"sha256": fmt.Sprintf("%x", sha256.Sum256(result.Bytes())), "rows": len(lines)})
}

// Preflight all rows before the first reservation. Then check each identity
// and digest again at publication. A partial retry reuses every source ID.
func publishShelf(ctx context.Context, repo *db.CatalogRepository, file *os.File, digest, rights string, end time.Time, save bool, env func(string) string, enc *json.Encoder) error {
	data, lines, err := reviewLines(file)
	if err != nil || fmt.Sprintf("%x", sha256.Sum256(data)) != digest {
		return errors.New("review digest mismatch or incomplete review")
	}
	folder, err := os.OpenRoot(filepath.Dir(file.Name()))
	if err != nil {
		return errors.New("review folder unavailable")
	}
	defer folder.Close()
	rows := make([]reviewRow, 0, len(lines))
	seen := map[string]bool{}
	for i, line := range lines {
		var row reviewRow
		if json.Unmarshal(line, &row) != nil || !catalog.ValidID(row.SourceID) || seen[row.SourceID] || !catalog.ValidID(row.Recording) || !localName(row.Original) {
			return fmt.Errorf("line %d: invalid review", i+1)
		}
		canonical, _ := json.Marshal(row)
		if !bytes.Equal(line, canonical) {
			return fmt.Errorf("line %d: not an original review", i+1)
		}
		seen[row.SourceID] = true
		rows = append(rows, row)
	}
	admitted := func(row reviewRow) (catalog.Audio, []byte, error) {
		identity, err := reviewIdentity(ctx, repo, row.Recording)
		identity.Original, identity.SourceID, identity.SHA256 = row.Original, row.SourceID, row.SHA256
		if err != nil || identity != row {
			return catalog.Audio{}, nil, errors.New("recording changed; review the new identity")
		}
		b, err := readSong(folder, row)
		if err != nil {
			return catalog.Audio{}, nil, err
		}
		a, err := inspectSong(b, row)
		return a, b, err
	}
	for i, row := range rows {
		if _, _, err := admitted(row); err != nil {
			return fmt.Errorf("line %d: %w", i+1, err)
		}
	}
	objects, err := storageFromEnv(env)
	if err != nil {
		return err
	}
	created := 0
	for i, row := range rows {
		a, b, err := admitted(row)
		if err == nil {
			a.Key, a.Expires, a.CanSave = storage.NewCatalogKey(), end, save
			var fresh bool
			fresh, err = publishAudio(ctx, repo, objects, a, b, rights)
			if fresh {
				created++
			}
		}
		if err != nil {
			return fmt.Errorf("line %d after %d confirmed copies: %w", i+1, i, err)
		}
	}
	return enc.Encode(map[string]any{"sha256": digest, "rows": len(rows), "created": created, "canSave": save, "expires": end})
}
