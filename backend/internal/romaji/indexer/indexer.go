// Package indexer keeps the stored romaji search keys up to date. It runs the
// Japanese dictionary in a child process that lives only while there is work, so
// a server at rest does not hold the dictionary in memory.
package indexer

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"time"

	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/logger"
)

// ChildFlag makes the server binary act as the dictionary process. It looks like
// a flag so that a test binary started by mistake rejects it and exits.
const ChildFlag = "-romaji-keys"

const (
	pollInterval = 30 * time.Second
	batchSize    = 200
)

// Run indexes new, renamed and edited tracks until ctx ends. The first pass also
// covers tracks that were already in the database.
func Run(ctx context.Context, store *db.RomajiRepository, log *logger.Logger) {
	ticker := time.NewTicker(pollInterval)
	defer ticker.Stop()
	for {
		if count, err := Update(ctx, store); err != nil && ctx.Err() == nil {
			log.Error(ctx, "Romaji search indexing will retry", nil, err)
		} else if count > 0 {
			log.Info(ctx, "Romaji search indexing completed", map[string]interface{}{"rows": count})
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

// Update indexes everything pending and returns how many rows it wrote. It starts
// the child only if something is pending.
func Update(ctx context.Context, store *db.RomajiRepository) (int, error) {
	return update(ctx, store, startChild)
}

// dictionary reads names. Tests share one in memory, as loading it is slow.
type dictionary interface {
	keys(Names) (string, error)
	close() error
}

func update(ctx context.Context, store *db.RomajiRepository, open func(context.Context) (dictionary, error)) (count int, err error) {
	pending, err := store.Pending(ctx, Version, batchSize)
	if err != nil || len(pending) == 0 {
		return 0, err
	}
	dict, err := open(ctx)
	if err != nil {
		return 0, err
	}
	defer func() {
		if closeErr := dict.close(); err == nil {
			err = closeErr
		}
	}()
	for {
		for _, row := range pending {
			keys, err := dict.keys(Names{Title: row.Title, Artist: row.Artist, Album: row.Album})
			if err != nil {
				return count, err
			}
			if err := store.Save(ctx, row, Version, keys); err != nil {
				return count, err
			}
			count++
		}
		if len(pending) < batchSize {
			return count, nil
		}
		if pending, err = store.Pending(ctx, Version, batchSize); err != nil {
			return count, err
		}
	}
}

type child struct {
	cmd     *exec.Cmd
	stdin   io.WriteCloser
	encoder *json.Encoder
	decoder *json.Decoder
}

func startChild(ctx context.Context) (dictionary, error) {
	path, err := os.Executable()
	if err != nil {
		return nil, fmt.Errorf("find romaji dictionary process: %w", err)
	}
	cmd := exec.CommandContext(ctx, path, ChildFlag)
	cmd.Env = []string{"GOMAXPROCS=1"} // it needs none of the server's secrets
	cmd.Stderr = os.Stderr
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, fmt.Errorf("open romaji dictionary input: %w", err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, fmt.Errorf("open romaji dictionary output: %w", err)
	}
	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("start romaji dictionary process: %w", err)
	}
	return &child{cmd: cmd, stdin: stdin, encoder: json.NewEncoder(stdin), decoder: json.NewDecoder(stdout)}, nil
}

func (c *child) keys(names Names) (string, error) {
	if err := c.encoder.Encode(names); err != nil {
		return "", fmt.Errorf("send to romaji dictionary process: %w", err)
	}
	var keys string
	if err := c.decoder.Decode(&keys); err != nil {
		return "", fmt.Errorf("read from romaji dictionary process: %w", err)
	}
	return keys, nil
}

// close ends the child, which exits when its input does.
func (c *child) close() error {
	_ = c.stdin.Close()
	if err := c.cmd.Wait(); err != nil {
		return fmt.Errorf("romaji dictionary process: %w", err)
	}
	return nil
}

// Child answers one JSON line of names with one JSON string of keys until in
// ends, and returns the process exit code.
func Child(in io.Reader, out io.Writer) int {
	read, err := newReader()
	if err != nil {
		fmt.Fprintln(os.Stderr, "load Japanese dictionary:", err)
		return 1
	}
	decoder, encoder := json.NewDecoder(bufio.NewReader(in)), json.NewEncoder(out)
	for {
		var names Names
		if err := decoder.Decode(&names); err == io.EOF {
			return 0
		} else if err != nil {
			fmt.Fprintln(os.Stderr, "read names:", err)
			return 1
		}
		if err := encoder.Encode(read.keys(names)); err != nil {
			fmt.Fprintln(os.Stderr, "write keys:", err)
			return 1
		}
	}
}
