package main

import (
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
	analyzeRequestTimeout  = 2 * time.Minute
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
func sourceTimingCutoff(ctx context.Context, received time.Time, relative []string, absolute string) time.Time {
	if ctx.Err() != nil {
		return time.Time{}
	}
	var remaining time.Duration
	if relative != nil {
		// Only an absent budget permits the legacy fallback.
		if len(relative) != 1 {
			return time.Time{}
		}
		ms, err := strconv.ParseInt(relative[0], 10, 64)
		if err != nil || ms <= 0 {
			return time.Time{}
		}
		// Prefer the clock-independent budget; an absolute timestamp cannot
		// safely break ties between unsynchronized clocks. Anchor at ingress,
		// not at MIR completion. The caller's reserve must cover transit to
		// this point and response/cleanup afterwards; HTTP provides no way
		// to recover arbitrary one-way delay from these headers.
		if ms > analyzeRequestTimeout.Milliseconds() {
			ms = analyzeRequestTimeout.Milliseconds()
		}
		remaining = time.Duration(ms) * time.Millisecond
	} else {
		ms, err := strconv.ParseInt(absolute, 10, 64)
		if err != nil || ms <= 0 {
			return time.Time{}
		}
		// Compatibility only: a wall deadline can shorten, but cannot
		// expand, this conservative receipt-origin window for old callers.
		remaining = time.UnixMilli(ms).Sub(received)
		if remaining > sourceTimingBudget {
			remaining = sourceTimingBudget
		}
	}
	cutoff := received.Add(remaining)
	if deadline, ok := ctx.Deadline(); ok {
		if local := deadline.Add(-analyzer.SourceTimingResponseReserve); local.Before(cutoff) {
			cutoff = local
		}
	}
	if !cutoff.After(received) {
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
	// Decode a whole JSON value without waiting for a newline or EOF: an
	// offering helper is waiting for our decision before sending more data.
	ordinary := &io.LimitedReader{R: stdout, N: maxMIRResponseBytes + 1}
	decoder := json.NewDecoder(ordinary)
	var result mirAnalysis
	decodeErr := decoder.Decode(&result)
	if decoder.InputOffset() > maxMIRResponseBytes || (decodeErr != nil && ordinary.N == 0) {
		return mirAnalysis{}, fmt.Errorf("MIR response exceeds %d byte limit", maxMIRResponseBytes)
	}
	if decodeErr == io.EOF {
		_ = stdin.Close()
		if err := cmd.Wait(); err != nil {
			return mirAnalysis{}, fmt.Errorf("MIR analysis failed: %v: %s", err, stderr.String())
		}
		return mirAnalysis{}, fmt.Errorf("MIR response was empty")
	}
	if decodeErr != nil {
		return mirAnalysis{}, fmt.Errorf("parse MIR response: %w", decodeErr)
	}
	if !result.SourcePCMOffer {
		// A pre-offer helper emits exactly one JSON result and exits normally.
		_ = stdin.Close()
		if !mirJSONEnded(decoder, ordinary) {
			return mirAnalysis{}, fmt.Errorf("invalid trailing data or byte limit exceeded in MIR response")
		}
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
	// Count a separate bounded message, preserving any bytes the first
	// decoder read past the ordinary object (normally just its newline).
	proof := &io.LimitedReader{R: io.MultiReader(decoder.Buffered(), stdout), N: maxMIRResponseBytes + 1}
	proofDecoder := json.NewDecoder(proof)
	var fingerprint sourceTimingFingerprint
	if proofDecoder.Decode(&fingerprint) != nil || !mirJSONEnded(proofDecoder, proof) || cmd.Wait() != nil || proofCtx.Err() != nil {
		return result, nil
	}
	result.sourceTiming = source.proveTiming(proofCtx, fingerprint)
	return result, nil
}

func mirJSONEnded(decoder *json.Decoder, limit *io.LimitedReader) bool {
	var extra json.RawMessage
	// EOF at the synthetic limit is not proof that the helper finished.
	return decoder.Decode(&extra) == io.EOF && limit.N > 0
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
