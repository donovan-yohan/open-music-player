package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os/exec"
	"strconv"
	"strings"
	"time"

	"github.com/openmusicplayer/backend/internal/analyzer"
)

const (
	maxNativeProofPCMBytes = 512 << 20
	maxEncodedProofBytes   = 512 << 20
	sourceTimingBudget     = 3 * time.Second
)

// Both decoders open this one completed, private download. Its identity is
// measured from the completed snapshot, not copied from a request or object metadata.
type downloadedAnalysisSource struct {
	path         string
	encodedBytes int64
}

// Private MIR output: full native, interleaved PCM in big-endian IEEE f32, before
// averaging channels or resampling. This digest never leaves the analyzer.
type sourcePCMFingerprint struct {
	RateHz   uint32 `json:"rate_hz"`
	Channels uint32 `json:"channels"`
	Frames   int64  `json:"frames"`
	PCMHash  string `json:"sha256"`
}

type sourceTimingFingerprint struct {
	PCM           sourcePCMFingerprint `json:"pcm"`
	EncodedSHA256 string               `json:"encoded_sha256"`
	EncodedBytes  int64                `json:"encoded_bytes"`
}

// Version 1 establishes the origin of the analyzer's beat coordinates in the
// retained decoded PCM, not in the container PTS, original pre-encode input, or
// any other decoder's clock. A playback consumer must establish its own match.
type sourceTimingReceipt struct {
	Version               int    `json:"version"`
	SourceSHA256          string `json:"source_sha256"`
	EncodedBytes          int64  `json:"encoded_bytes"`
	SourceRateHz          uint32 `json:"source_rate_hz"`
	SourceFrames          int64  `json:"source_frames"`
	SourceTimeOriginFrame int    `json:"source_time_origin_frame"`
}

// The caller's cutoff authorizes optional work only. Ordinary analysis keeps its
// existing service context even for a missing, stale or shorter caller cutoff.
func sourceTimingCutoff(ctx context.Context, wire string) time.Time {
	ms, err := strconv.ParseInt(wire, 10, 64)
	if err != nil || ms <= 0 || ctx.Err() != nil {
		return time.Time{}
	}
	now := time.Now()
	cutoff := now.Add(time.UnixMilli(ms).Sub(now))
	if deadline, ok := ctx.Deadline(); ok {
		if local := deadline.Add(-analyzer.SourceTimingResponseReserve); local.Before(cutoff) {
			cutoff = local
		}
	}
	if !cutoff.After(now) {
		return time.Time{}
	}
	return cutoff
}

// The helper first flushes ordinary MIR and offers the actual pre-resample
// buffer. It cannot start the hash until Go admits it. Once the ordinary result
// is in hand, neither a failed nor an unresponsive fingerprint can strand it.
func runMIRTimingOffer(ctx context.Context, cmd *exec.Cmd, source downloadedAnalysisSource, cutoff time.Time) (mirAnalysis, error) {
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return mirAnalysis{}, err
	}
	defer stdout.Close()
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return mirAnalysis{}, err
	}
	defer stdin.Close()
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	cmd.WaitDelay = 100 * time.Millisecond // bounded pipe cleanup for the helper
	if err := cmd.Start(); err != nil {
		return mirAnalysis{}, err
	}
	defer func() {
		if cmd.ProcessState == nil {
			_ = cmd.Process.Kill()
			_ = cmd.Wait()
		}
	}()
	scan := bufio.NewScanner(stdout)
	scan.Buffer(nil, maxMIRResponseBytes+1)
	if !scan.Scan() {
		if scan.Err() != nil {
			return mirAnalysis{}, fmt.Errorf("read MIR response: %w", scan.Err())
		}
		if err := cmd.Wait(); err != nil {
			return mirAnalysis{}, fmt.Errorf("MIR analysis failed: %v: %s", err, stderr.String())
		}
		return mirAnalysis{}, fmt.Errorf("MIR response was empty")
	}
	result, err := parseMIRResponse(scan.Bytes())
	if err != nil {
		return mirAnalysis{}, err
	}
	if !result.SourcePCMOffer {
		// A pre-offer helper emits exactly one JSON result and exits normally.
		if err := cmd.Wait(); err != nil {
			return mirAnalysis{}, fmt.Errorf("MIR analysis failed: %v: %s", err, stderr.String())
		}
		return result, nil
	}

	now := time.Now()
	if ctx.Err() != nil || !cutoff.After(now) || !source.canProveTiming() {
		return result, nil
	}
	if cap := now.Add(sourceTimingBudget); cap.Before(cutoff) {
		cutoff = cap
	}
	proofCtx, cancel := context.WithDeadline(ctx, cutoff)
	defer cancel()
	stop := context.AfterFunc(proofCtx, func() {
		_ = cmd.Process.Kill()
		_ = stdout.Close()
	})
	defer stop()
	if _, err := stdin.Write([]byte{'1'}); err != nil {
		return result, nil
	}
	_ = stdin.Close()
	var fingerprint sourceTimingFingerprint
	if !scan.Scan() || json.Unmarshal(scan.Bytes(), &fingerprint) != nil || cmd.Wait() != nil || proofCtx.Err() != nil {
		return result, nil
	}
	result.sourceTiming = source.proveTiming(proofCtx, fingerprint)
	return result, nil
}

func (s downloadedAnalysisSource) canProveTiming() bool {
	return s.encodedBytes > 0 && s.encodedBytes <= maxEncodedProofBytes
}

func (s downloadedAnalysisSource) proveTiming(ctx context.Context, fingerprint sourceTimingFingerprint) *sourceTimingReceipt {
	mir := fingerprint.PCM
	if ctx.Err() != nil || fingerprint.EncodedBytes != s.encodedBytes || len(fingerprint.EncodedSHA256) != sha256.Size*2 ||
		strings.ToLower(fingerprint.EncodedSHA256) != fingerprint.EncodedSHA256 ||
		mir.RateHz < 8000 || mir.RateHz > 48000 ||
		mir.Channels == 0 || mir.Channels > 2 || mir.Frames <= 0 ||
		mir.Frames > maxNativeProofPCMBytes/(4*int64(mir.Channels)) || len(mir.PCMHash) != sha256.Size*2 {
		return nil
	}
	var encodedDigest [sha256.Size]byte
	if _, err := hex.Decode(encodedDigest[:], []byte(fingerprint.EncodedSHA256)); err != nil || !matchesNativePCM(ctx, s.path, mir) {
		return nil
	}
	return &sourceTimingReceipt{
		Version: 1, SourceSHA256: "sha256:" + fingerprint.EncodedSHA256, EncodedBytes: s.encodedBytes,
		SourceRateHz: mir.RateHz, SourceFrames: mir.Frames, SourceTimeOriginFrame: 0,
	}
}

func matchesNativePCM(ctx context.Context, path string, mir sourcePCMFingerprint) bool {
	// As in the waveform path, select FFmpeg's default audio stream with -vn.
	// Keep its native rate/channels: only PCM packing is specified, not a
	// resampler, remap, seek, timestamp offset, or duration cutoff. AU gives
	// the *output* format in a small fixed header even on a streaming pipe.
	cmd := exec.CommandContext(ctx, "ffmpeg", "-hide_banner", "-nostdin", "-loglevel", "error", "-xerror",
		"-i", path, "-vn", "-c:a", "pcm_f32be", "-f", "au", "pipe:1")
	stdout, err := cmd.StdoutPipe()
	if err != nil || cmd.Start() != nil {
		return false
	}
	defer func() {
		// The normal path has already reaped the child. On an early refusal a
		// writer may still be blocked on the pipe, so kill it before reaping.
		if cmd.ProcessState == nil {
			_ = cmd.Process.Kill()
			_ = cmd.Wait()
		}
	}()
	stop := context.AfterFunc(ctx, func() { _ = stdout.Close() })
	defer stop()
	var header [24]byte
	if _, err := io.ReadFull(stdout, header[:]); err != nil {
		return false
	}
	offset := binary.BigEndian.Uint32(header[4:8])
	if string(header[:4]) != ".snd" || offset < uint32(len(header)) || offset > 4096 ||
		binary.BigEndian.Uint32(header[8:12]) != 0xffffffff || // streaming AU: unknown data size
		binary.BigEndian.Uint32(header[12:16]) != 6 || // IEEE f32
		binary.BigEndian.Uint32(header[16:20]) != mir.RateHz ||
		binary.BigEndian.Uint32(header[20:24]) != mir.Channels {
		return false
	}
	if _, err := io.CopyN(io.Discard, stdout, int64(offset)-int64(len(header))); err != nil {
		return false
	}
	exactBytes := mir.Frames * int64(mir.Channels) * 4
	digest := sha256.New()
	count, err := io.Copy(digest, io.LimitReader(stdout, exactBytes+1))
	if err != nil || count != exactBytes || cmd.Wait() != nil || ctx.Err() != nil {
		return false
	}
	// Equality includes sample values at every native frame, not merely an
	// extent that could match despite different priming or a shifted origin.
	return fmt.Sprintf("%x", digest.Sum(nil)) == mir.PCMHash
}
