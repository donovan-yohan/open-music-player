package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"

	"github.com/openmusicplayer/backend/internal/analyzer"
)

const (
	chordSampleRate      = 22050
	chordSampleBytes     = 2
	maxChordPCMBytes     = int64(analyzer.MaxChordDurationMS) * chordSampleRate * chordSampleBytes / 1000
	maxChordWorkerOutput = 512 << 10
	chordTimeout         = 75 * time.Second
)

// A separate single slot prevents chord admission from queueing requests or
// taking the slot of an ordinary waveform/MIR analysis.
type chordRuntime struct {
	bin     string
	version string
	ffmpeg  string
	slot    chan struct{}
	timeout time.Duration
}

func loadChordRuntime(ctx context.Context, bin, version, authToken string) (*chordRuntime, error) {
	if bin == "" && version == "" {
		return nil, nil
	}
	if !filepath.IsAbs(bin) || !analyzer.ValidChordAnalyzerVersion(version) || authToken == "" {
		return nil, errors.New("absolute worker path, valid version and service token required")
	}
	if !directChordTool(bin) {
		return nil, errors.New("Chordino must be a trusted standalone native executable, not a wrapper")
	}
	ffmpeg, err := exec.LookPath("ffmpeg")
	if err != nil || !filepath.IsAbs(ffmpeg) || !directChordTool(ffmpeg) {
		return nil, errors.New("a trusted standalone native FFmpeg executable is required on the service PATH")
	}
	dir, err := os.MkdirTemp("", "omp-chord-version-")
	if err != nil {
		return nil, errors.New("worker scratch directory unavailable")
	}
	defer os.RemoveAll(dir)
	probeCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	output, err := chordCommandOutput(probeCtx, dir, bin, 1024, "--version")
	fields := strings.Fields(string(output))
	if err != nil || len(fields) < 2 || fields[0] != "chordino" || fields[1] != version {
		return nil, errors.New("worker did not report the configured version")
	}
	return &chordRuntime{bin: bin, version: version, ffmpeg: ffmpeg, slot: make(chan struct{}, 1), timeout: chordTimeout}, nil
}

// The worker owns a direct process, not an arbitrary process tree. Runtime
// images use Linux ELF and the local analyzer uses macOS Mach-O. Refuse script
// wrappers; an operator must still provide trusted, immutable binaries that
// don't delegate to child processes. Header checking is not a sandbox.
func directChordTool(path string) bool {
	info, err := os.Stat(path)
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0111 == 0 {
		return false
	}
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()
	var magic [4]byte
	if _, err := io.ReadFull(f, magic[:]); err != nil {
		return false
	}
	switch runtime.GOOS {
	case "linux":
		return string(magic[:]) == "\x7fELF"
	case "darwin":
		switch binary.BigEndian.Uint32(magic[:]) {
		case 0xfeedface, 0xcefaedfe, 0xfeedfacf, 0xcffaedfe, 0xcafebabe, 0xcafebabf:
			return true
		}
	}
	return false
}

// Canonical PCM can go directly to Chordino. Checking the entire simple WAV
// header against the actual byte count prevents a size field from becoming the
// authority for the timeline or for how many bytes Chordino will process.
func (r *chordRuntime) normalize(ctx context.Context, dir, source, wav string) (int64, error) {
	file, err := os.Open(source)
	if err != nil {
		return 0, err
	}
	info, statErr := file.Stat()
	var header [44]byte
	_, readErr := io.ReadFull(file, header[:])
	_ = file.Close()
	if statErr != nil {
		return 0, statErr
	}
	if readErr != nil && readErr != io.ErrUnexpectedEOF && readErr != io.EOF {
		return 0, readErr
	}
	size := info.Size() - int64(len(header))
	if readErr == nil && size > 0 && size <= analyzer.MaxChordSourceBytes && size%chordSampleBytes == 0 &&
		bytes.Equal(header[:], chordWAVHeader(uint32(size))) {
		if size > maxChordPCMBytes {
			return 0, errChordTooLarge
		}
		if err := os.Rename(source, wav); err != nil {
			return 0, err
		}
		return size / chordSampleBytes, nil
	}
	return r.decode(ctx, dir, source, wav)
}

// Only a fixed, local object path reaches FFmpeg. Constrain demuxers and
// protocols so a playlist cannot supply another input. Keep the MOV demuxer's
// default of disabled external data references (enable_drefs=false). The
// canonical mono WAV both normalizes codecs and supplies an actual sample count.
func (r *chordRuntime) decode(ctx context.Context, dir, source, wav string) (int64, error) {
	file, err := os.OpenFile(wav, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return 0, err
	}
	defer file.Close()
	if _, err := file.Write(make([]byte, 44)); err != nil {
		return 0, err
	}
	out := &chordOutput{dest: file, limit: maxChordPCMBytes}
	cmd := chordCommand(ctx, dir, r.ffmpeg,
		"-nostdin", "-hide_banner", "-v", "error", "-xerror", "-max_alloc", "67108864",
		"-filter_threads", "1", "-threads", "1", "-max_streams", "32", "-protocol_whitelist", "file",
		"-format_whitelist", "wav,mp3,flac,ogg,matroska,webm,mov,mp4,m4a,3gp,3g2,mj2,aac,aiff",
		"-i", source,
		"-map", "0:a:0", "-vn", "-sn", "-dn", "-map_metadata", "-1",
		"-ac", "1", "-ar", strconv.Itoa(chordSampleRate), "-c:a", "pcm_s16le", "-f", "s16le", "pipe:1")
	cmd.Stdout = out
	cmdErr := cmd.Run()
	if out.exceeded {
		return 0, errChordTooLarge
	}
	// exec can report a local stdout-copy error as a decoder exit if the
	// failed file write closes its pipe. Prefer the known scratch failure.
	if out.writeErr != nil {
		return 0, out.writeErr
	}
	if cmdErr != nil {
		var exit *exec.ExitError
		if errors.As(cmdErr, &exit) && exit.ExitCode() > 0 {
			return 0, errChordDecode
		}
		return 0, cmdErr // launch/wait failure or signal; redacted by the handler
	}
	if out.written == 0 {
		return 0, errChordDecode
	}
	if out.written%chordSampleBytes != 0 {
		return 0, errChordWorker
	}
	if _, err := file.WriteAt(chordWAVHeader(uint32(out.written)), 0); err != nil {
		return 0, err
	}
	if err := file.Close(); err != nil {
		return 0, err
	}
	return out.written / chordSampleBytes, nil
}

func chordWAVHeader(size uint32) []byte {
	header := make([]byte, 44)
	copy(header[:], "RIFF")
	binary.LittleEndian.PutUint32(header[4:], size+36)
	copy(header[8:], "WAVEfmt ")
	binary.LittleEndian.PutUint32(header[16:], 16) // fmt chunk length
	binary.LittleEndian.PutUint16(header[20:], 1)  // PCM
	binary.LittleEndian.PutUint16(header[22:], 1)  // mono
	binary.LittleEndian.PutUint32(header[24:], chordSampleRate)
	binary.LittleEndian.PutUint32(header[28:], chordSampleRate*chordSampleBytes)
	binary.LittleEndian.PutUint16(header[32:], chordSampleBytes)
	binary.LittleEndian.PutUint16(header[34:], chordSampleBytes*8)
	copy(header[36:], "data")
	binary.LittleEndian.PutUint32(header[40:], size)
	return header
}

func (r *chordRuntime) analyze(ctx context.Context, dir, wav string, frames int64) ([]analyzer.ChordSegment, error) {
	output, err := chordCommandOutput(ctx, dir, r.bin, maxChordWorkerOutput, "--format", "lab", wav)
	if err != nil {
		return nil, errChordWorker
	}
	return parseChordLab(output, frames)
}

func chordCommand(ctx context.Context, dir, bin string, args ...string) *exec.Cmd {
	// CommandContext cancels the direct child when the request context ends
	// or its deadline fires. Library removal only fences API publication; it
	// does not cancel an admitted worker or cause a process-tree signal.
	cmd := exec.CommandContext(ctx, bin, args...)
	cmd.Dir = dir
	// Do not pass storage credentials, proxy config or user plugin paths to
	// either subprocess. This is environment isolation, not an OS sandbox.
	cmd.Env = []string{"HOME=" + dir, "XDG_CONFIG_HOME=" + dir, "VAMP_PATH=" + dir, "TMPDIR=" + dir, "LANG=C", "LC_ALL=C"}
	cmd.WaitDelay = time.Second
	// nil stdin/stderr go to the null device; never retain raw worker logs.
	return cmd
}

func chordCommandOutput(ctx context.Context, dir, bin string, limit int64, args ...string) ([]byte, error) {
	var buf bytes.Buffer
	out := &chordOutput{dest: &buf, limit: limit}
	cmd := chordCommand(ctx, dir, bin, args...)
	cmd.Stdout = out
	if err := cmd.Run(); err != nil || out.exceeded {
		return nil, errChordWorker
	}
	return buf.Bytes(), nil
}

// A hard limit enforced during the process, not after retaining its output.
type chordOutput struct {
	dest     io.Writer
	limit    int64
	written  int64
	exceeded bool
	writeErr error
}

func (o *chordOutput) Write(p []byte) (int, error) {
	if int64(len(p)) > o.limit-o.written {
		o.exceeded = true
		return 0, errChordTooLarge
	}
	n, err := o.dest.Write(p)
	o.written += int64(n)
	if n != len(p) && err == nil {
		err = io.ErrShortWrite
	}
	o.writeErr = err
	return n, err
}

func parseChordLab(body []byte, frames int64) ([]analyzer.ChordSegment, error) {
	// Chordino LAB prints seconds to six decimal places. Measure actual bounds
	// in the same units before rounding to the normalized millisecond wire.
	maxUS := (frames*1000000 + chordSampleRate/2) / chordSampleRate
	var prevEnd int64
	rows := 0
	segments := make([]analyzer.ChordSegment, 0)
	scan := bufio.NewScanner(bytes.NewReader(body))
	scan.Buffer(make([]byte, 128), 128)
	for scan.Scan() {
		rows++
		if rows > analyzer.MaxChordSegments {
			return nil, errChordWorker
		}
		parts := strings.Split(scan.Text(), "\t")
		if len(parts) != 3 || !analyzer.ValidChordSymbol(parts[2]) {
			return nil, errChordWorker
		}
		start, startOK := chordLabTime(parts[0])
		end, endOK := chordLabTime(parts[1])
		if !startOK || !endOK || start < prevEnd || end <= start || end > maxUS {
			return nil, errChordWorker
		}
		prevEnd = end
		startMS, endMS := int((start+500)/1000), int((end+500)/1000)
		if endMS > startMS {
			segments = append(segments, analyzer.ChordSegment{StartMS: startMS, EndMS: endMS, Symbol: parts[2]})
		}
	}
	if scan.Err() != nil || len(segments) == 0 {
		return nil, errChordWorker
	}
	return segments, nil
}

func chordLabTime(s string) (int64, bool) {
	whole, fraction, ok := strings.Cut(s, ".")
	if !ok || len(whole) < 1 || len(whole) > 3 || len(fraction) != 6 {
		return 0, false
	}
	var micros int64
	for _, part := range []string{whole, fraction} {
		for _, char := range part {
			if char < '0' || char > '9' {
				return 0, false
			}
			micros = micros*10 + int64(char-'0')
		}
	}
	return micros, true
}
