package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/openmusicplayer/backend/internal/analyzer"
	"github.com/openmusicplayer/backend/internal/config"
	"github.com/openmusicplayer/backend/internal/db"
)

func TestPlayAlongCompositionPinsWorkerAndHidesByteIdentity(t *testing.T) {
	if h, err := newPlayAlongHandlers(t.Context(), &config.Config{}, nil, nil, nil); err != nil || h != nil {
		t.Fatalf("default setup must be disabled: %v", err)
	}
	if h, err := newPlayAlongHandlers(t.Context(), &config.Config{PlayAlongLyricsEnabled: true}, nil, nil, nil); err != nil || h == nil || h.AnalyzeChords != nil || h.ResolveLyrics == nil {
		t.Fatalf("lyrics-only setup requires no chord worker: %v", err)
	} else {
		h.Close()
	}
	if h, err := newPlayAlongHandlers(t.Context(), &config.Config{PlayAlongChordVersion: "1.2.0"}, nil, nil, nil); err == nil || h != nil {
		t.Fatal("chord opt-in must not use an unauthenticated or missing worker")
	}
	const authToken = "fixture-key"
	source := db.PlayAlongSource{
		TrackID: 1, StorageKey: "tracks/example.wav", SHA256: "sha256:" + strings.Repeat("a", 64),
		Size: 128, DurationMS: 2000, SourceDurationMS: 1600,
	}
	for _, tc := range []struct{ pin, model string }{
		{"1.2.0", "1.2.0"}, {"1.2.0", "1.3.0"},
		{"1.3.0", "1.3.0"}, {"1.3.0", "1.2.0"},
	} {
		t.Run(tc.pin+"/worker-"+tc.model, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				var req analyzer.ChordRequest
				if r.Method != http.MethodPost || r.URL.Path != "/chords" || r.Header.Get("Authorization") != "Bearer "+authToken || json.NewDecoder(r.Body).Decode(&req) != nil ||
					req.StorageKey != source.StorageKey || req.SourceSHA256 != source.SHA256 || req.SourceBytes != source.Size || req.DurationMS != 1600 {
					t.Error("worker did not receive the exact committed source")
					w.WriteHeader(http.StatusBadRequest)
					return
				}
				_ = json.NewEncoder(w).Encode(analyzer.ChordChart{
					Analyzer: analyzer.ChordAnalyzerName, AnalyzerVersion: tc.model, SourceSHA256: source.SHA256,
					DurationMS: 1560, Segments: []analyzer.ChordSegment{{StartMS: 0, EndMS: 1000, Symbol: "Am"}},
				})
			}))
			defer server.Close()
			worker, err := analyzer.NewServiceClient(analyzer.ServiceConfig{Enabled: true, BaseURL: server.URL, AuthToken: authToken})
			if err != nil {
				t.Fatal(err)
			}
			h, err := newPlayAlongHandlers(t.Context(), &config.Config{PlayAlongChordVersion: tc.pin, AnalyzerAuthToken: authToken}, nil, nil, worker)
			if err != nil {
				t.Fatal(err)
			}
			defer h.Close()
			chart, err := h.AnalyzeChords(t.Context(), source)
			if tc.model != tc.pin {
				if err == nil || len(chart) != 0 {
					t.Fatal("an unexpected model version produced a public chart")
				}
				return
			}
			if err != nil || !strings.Contains(string(chart), `"analyzer_version":"`+tc.pin+`"`) || !strings.Contains(string(chart), `"symbol":"Am"`) ||
				strings.Contains(string(chart), "sha256") || strings.Contains(string(chart), source.StorageKey) {
				t.Fatalf("expected a musical chart without internal identifiers: %s (%v)", chart, err)
			}
		})
	}
}
