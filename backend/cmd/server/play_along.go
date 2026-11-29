package main

import (
	"context"
	"encoding/json"
	"errors"

	"github.com/openmusicplayer/backend/internal/analyzer"
	"github.com/openmusicplayer/backend/internal/api"
	"github.com/openmusicplayer/backend/internal/config"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
	"github.com/openmusicplayer/backend/internal/playalong/lyrics"
)

func newPlayAlongHandlers(ctx context.Context, cfg *config.Config, database *db.DB, mb *musicbrainz.Client, worker *analyzer.ServiceClient) (*api.PlayAlongHandlers, error) {
	modelVersion := cfg.PlayAlongChordVersion
	if !cfg.PlayAlongLyricsEnabled && modelVersion == "" {
		return nil, nil
	}
	options := api.PlayAlongConfig{Repository: db.NewPlayAlongRepository(database, modelVersion)}
	if cfg.PlayAlongLyricsEnabled {
		var lookup func(context.Context, string) ([]string, error)
		if mb != nil {
			lookup = mb.PlayAlongISRCs
		}
		resolver := lyrics.New("SoundQ/"+version+" (https://github.com/donovan-yohan/open-music-player)", lookup)
		options.ResolveLyrics = func(ctx context.Context, source db.PlayAlongSource) api.PlayAlongLyricResult {
			native, ok := source.NativeLyricSource()
			if !ok {
				return api.PlayAlongLyricResult{Status: "unavailable"}
			}
			track, err := resolver.Resolve(ctx, lyrics.Request{
				Title: native.Title, Artist: native.Artist, Album: native.Album, Version: native.Version,
				RecordingID: source.RecordingID, DurationMS: native.DurationMS, Verified: source.Verified,
			})
			switch {
			case errors.Is(err, lyrics.ErrNotFound):
				return api.PlayAlongLyricResult{Status: "not_found"}
			case err != nil:
				return api.PlayAlongLyricResult{Status: "retryable"}
			case track.Instrumental:
				return api.PlayAlongLyricResult{Status: "instrumental"}
			}
			cues, err := json.Marshal(track)
			if err != nil {
				return api.PlayAlongLyricResult{Status: "retryable"}
			}
			return api.PlayAlongLyricResult{Status: "ready", Cues: cues}
		}
	}
	if modelVersion != "" {
		if !analyzer.ValidChordAnalyzerVersion(modelVersion) || worker == nil || cfg.AnalyzerAuthToken == "" {
			return nil, errors.New("Play Along chords require a valid model version and authenticated analyzer")
		}
		options.AnalyzeChords = func(ctx context.Context, source db.PlayAlongSource) (json.RawMessage, error) {
			chart, err := worker.AnalyzeChords(ctx, analyzer.ChordRequest{
				StorageKey: source.StorageKey, DurationMS: source.TimelineDurationMS(), SourceSHA256: source.SHA256, SourceBytes: source.Size,
			})
			if err != nil {
				return nil, err
			}
			if chart.AnalyzerVersion != modelVersion {
				return nil, errors.New("unexpected Play Along chord analyzer version")
			}
			return chart.PublicJSON()
		}
	}
	return api.NewPlayAlongHandlers(ctx, options), nil
}
