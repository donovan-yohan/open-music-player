package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"time"
	"unicode/utf8"

	"github.com/openmusicplayer/backend/internal/analyzer"
)

const chordRequestLimit = 4096

var (
	errChordTooLarge   = errors.New("chord source exceeds supported size or duration")
	errChordUnreadable = errors.New("could not read chord source")
	errChordDecode     = errors.New("could not decode chord source")
	errChordWorker     = errors.New("chord worker failed or returned invalid output")
)

func (s *analyzerServer) handleChords(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		writeChordError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	if s.authToken == "" || len(r.Header.Values("Authorization")) != 1 ||
		subtle.ConstantTimeCompare([]byte(r.Header.Get("Authorization")), []byte("Bearer "+s.authToken)) != 1 {
		writeChordError(w, http.StatusUnauthorized, "unauthorized")
		return
	}
	if s.chords == nil {
		writeChordError(w, http.StatusServiceUnavailable, "chord analysis disabled")
		return
	}
	defer r.Body.Close()
	// Keep an authenticated slow body from holding an analyzer socket indefinitely.
	control := http.NewResponseController(w)
	_ = control.SetReadDeadline(time.Now().Add(5 * time.Second))
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, chordRequestLimit))
	_ = control.SetReadDeadline(time.Time{})
	if err != nil {
		var tooLarge *http.MaxBytesError
		if errors.As(err, &tooLarge) {
			writeChordError(w, http.StatusRequestEntityTooLarge, "chord request exceeds byte limit")
		} else {
			writeChordError(w, http.StatusBadRequest, "could not read chord request")
		}
		return
	}
	req, err := parseChordRequest(raw)
	if err != nil {
		writeChordError(w, http.StatusBadRequest, "invalid chord request JSON")
		return
	}
	if err := req.Validate(); err != nil {
		writeChordError(w, http.StatusUnprocessableEntity, err.Error())
		return
	}
	select {
	case s.chords.slot <- struct{}{}:
		defer func() { <-s.chords.slot }()
	default:
		w.Header().Set("Retry-After", "1")
		writeChordError(w, http.StatusTooManyRequests, "chord worker busy")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), s.chords.timeout)
	defer cancel()
	chart, err := s.generateChordChart(ctx, req)
	switch {
	case ctx.Err() != nil:
		writeChordError(w, http.StatusRequestTimeout, "chord analysis deadline exceeded")
	case err == nil:
		writeJSON(w, http.StatusOK, chart)
	case errors.Is(err, analyzer.ErrChordSourceMismatch):
		writeChordError(w, http.StatusConflict, err.Error())
	case errors.Is(err, errChordTooLarge):
		writeChordError(w, http.StatusRequestEntityTooLarge, err.Error())
	case errors.Is(err, errChordDecode):
		writeChordError(w, http.StatusUnprocessableEntity, err.Error())
	case errors.Is(err, errChordUnreadable), errors.Is(err, errChordWorker):
		writeChordError(w, http.StatusBadGateway, err.Error())
	default:
		writeChordError(w, http.StatusInternalServerError, "chord analysis failed")
	}
}

func writeChordError(w http.ResponseWriter, status int, message string) {
	writeJSON(w, status, map[string]string{"error": message})
}

// Only these exact field names may cross the worker wire; no URL, track metadata,
// duplicate keys, or case-folded aliases are admitted.
func parseChordRequest(raw []byte) (analyzer.ChordRequest, error) {
	var req analyzer.ChordRequest
	invalid := errors.New("invalid chord request JSON")
	if !utf8.Valid(raw) {
		return req, invalid
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	if token, err := dec.Token(); err != nil || token != json.Delim('{') {
		return req, invalid
	}
	fields := map[string]any{
		"storage_key": &req.StorageKey, "duration_ms": &req.DurationMS,
		"source_sha256": &req.SourceSHA256, "source_bytes": &req.SourceBytes,
	}
	for dec.More() {
		key, err := dec.Token()
		name, ok := key.(string)
		dest, allowed := fields[name]
		var value json.RawMessage
		if err != nil || !ok || !allowed || dec.Decode(&value) != nil || bytes.Equal(value, []byte("null")) || json.Unmarshal(value, dest) != nil {
			return req, invalid
		}
		delete(fields, name)
	}
	if token, err := dec.Token(); err != nil || token != json.Delim('}') || dec.Decode(new(json.RawMessage)) != io.EOF {
		return req, invalid
	}
	return req, nil
}

func (s *analyzerServer) generateChordChart(ctx context.Context, req analyzer.ChordRequest) (analyzer.ChordChart, error) {
	dir, err := os.MkdirTemp("", "omp-chords-")
	if err != nil {
		return analyzer.ChordChart{}, err
	}
	defer os.RemoveAll(dir)
	source := filepath.Join(dir, "source")
	digest, err := s.copyChordSource(ctx, req, source)
	if err != nil {
		return analyzer.ChordChart{}, err
	}
	wav := filepath.Join(dir, "normalized.wav")
	frames, err := s.chords.normalize(ctx, dir, source, wav)
	if err != nil {
		return analyzer.ChordChart{}, err
	}
	durationMS := int((frames*1000 + chordSampleRate/2) / chordSampleRate)
	if durationMS == 0 {
		return analyzer.ChordChart{}, errChordDecode
	}
	if !analyzer.ChordDurationMatches(req.DurationMS, durationMS) {
		return analyzer.ChordChart{}, analyzer.ErrChordSourceMismatch
	}
	segments, err := s.chords.analyze(ctx, dir, wav, frames)
	if err != nil {
		return analyzer.ChordChart{}, err
	}
	chart := analyzer.ChordChart{
		Analyzer: analyzer.ChordAnalyzerName, AnalyzerVersion: s.chords.version, SourceSHA256: digest,
		DurationMS: durationMS, Segments: segments,
	}
	if err := chart.ValidateFor(req); err != nil {
		return analyzer.ChordChart{}, errChordWorker
	}
	return chart, nil
}

func (s *analyzerServer) copyChordSource(ctx context.Context, req analyzer.ChordRequest, path string) (result string, err error) {
	r, info, err := s.storage.GetObject(ctx, req.StorageKey)
	if err != nil {
		return "", errChordUnreadable
	}
	defer func() {
		// Only a clean read/close can prove object disagreement. Preserve a
		// confirmed cap violation or a local scratch failure independently.
		if closeErr := r.Close(); closeErr != nil && (err == nil || errors.Is(err, analyzer.ErrChordSourceMismatch)) {
			result, err = "", errChordUnreadable
		}
	}()
	expected := req.SourceBytes
	if info != nil && info.Size > 0 {
		if info.Size > analyzer.MaxChordSourceBytes {
			return "", errChordTooLarge
		}
		if expected > 0 && expected != info.Size {
			return "", analyzer.ErrChordSourceMismatch
		}
		expected = info.Size
	}
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return "", err
	}
	digest := sha256.New()
	limit := analyzer.MaxChordSourceBytes
	if expected > 0 {
		limit = expected
	}
	out := &chordOutput{dest: io.MultiWriter(file, digest), limit: limit + 1}
	n, readErr := io.Copy(out, io.LimitReader(r, limit+1))
	closeErr := file.Close()
	if out.writeErr != nil {
		return "", out.writeErr
	}
	if closeErr != nil {
		return "", closeErr
	}
	if n > analyzer.MaxChordSourceBytes {
		return "", errChordTooLarge
	}
	if readErr != nil {
		return "", errChordUnreadable
	}
	if expected > 0 && n != expected {
		return "", analyzer.ErrChordSourceMismatch
	}
	if n == 0 {
		return "", errChordUnreadable
	}
	result = fmt.Sprintf("sha256:%x", digest.Sum(nil))
	if req.SourceSHA256 != "" && result != req.SourceSHA256 {
		return "", analyzer.ErrChordSourceMismatch
	}
	return result, nil
}
