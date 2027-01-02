package discovery

import (
	"context"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/openmusicplayer/backend/internal/download"
)

// readableSoundCloud answers searches with its rows and reads with access. A read
// of anything else never ends.
type readableSoundCloud struct {
	rows   []Candidate
	access map[string]error
	reads  *atomic.Int32
}

func (p readableSoundCloud) Name() string { return "soundcloud" }
func (p readableSoundCloud) Search(context.Context, string, int) ([]Candidate, error) {
	return p.rows, nil
}
func (p readableSoundCloud) readTrack(ctx context.Context, sourceURL string) (Candidate, error) {
	p.reads.Add(1)
	if err, known := p.access[sourceURL]; known {
		return Candidate{}, err
	}
	<-ctx.Done()
	return Candidate{}, ctx.Err()
}

func TestFindRecordingSourceSkipsWhatCannotBeDownloaded(t *testing.T) {
	song := RecordingFacts{Title: "Pop Off Pop Off", Artists: []string{"KiiiKiii"}, LengthMs: 141285}
	row := func(provider, url, title, uploader string) Candidate {
		return Candidate{Provider: provider, SourceURL: url, Title: title, Uploader: uploader, DurationMs: 141331, Downloadable: true}
	}
	const video, official, stuck, repost = "https://www.youtube.com/watch?v=aaaaaaaaaaa", "https://soundcloud.com/kiiikiii/pop-off", "https://soundcloud.com/stuck/pop-off", "https://soundcloud.com/someone/pop-off"
	access := map[string]error{official: download.ErrProtectedSource, repost: nil}
	onOfficial, onStuck := row("soundcloud", official, "Pop Off Pop Off", "KiiiKiii"), row("soundcloud", stuck, "Pop Off Pop Off", "KiiiKiii")
	onRepost, unrelated := row("soundcloud", repost, "KiiiKiii - Pop Off Pop Off", "someone"), row("soundcloud", "https://soundcloud.com/someone/else", "Another Song", "someone")
	for _, tt := range []struct {
		name       string
		youtube    []Candidate
		soundcloud []Candidate
		want       string
		reads      int32
	}{
		{"only a protected upload", nil, []Candidate{onOfficial, unrelated}, "", 1},
		{"the next match is used", nil, []Candidate{onOfficial, onRepost}, repost, 2},
		{"a check that never ends is no yes", nil, []Candidate{onStuck}, "", 1},
		{"nor does it hide the next match", nil, []Candidate{onStuck, onRepost}, repost, 2},
		{"YouTube is not read", []Candidate{row("youtube", video, "KiiiKiii - Pop Off Pop Off", "someone")}, []Candidate{onOfficial}, video, 1},
	} {
		t.Run(tt.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				reads := new(atomic.Int32)
				youtube := recordingSearchProvider{"youtube", func(context.Context, string, int) ([]Candidate, error) { return tt.youtube, nil }}
				service := NewService(ServiceConfig{DefaultProviders: []string{"youtube", "soundcloud"}, Providers: []Provider{youtube, readableSoundCloud{tt.soundcloud, access, reads}}})
				started := time.Now()
				if got := service.FindRecordingSource(t.Context(), song); got != tt.want || reads.Load() != tt.reads || time.Since(started) > uploadReadTimeout {
					t.Fatalf("got %q, want %q; %d reads in %s", got, tt.want, reads.Load(), time.Since(started))
				}
			})
		})
	}
}

// Reads share the provider's slots across requests.
func TestUploadReadsAreBounded(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var running, most atomic.Int32
		provider := NewYTDLPProvider("soundcloud", "scsearch", "")
		provider.commandRunner = func(context.Context, []string) ([]byte, error) {
			most.Store(max(most.Load(), running.Add(1)))
			defer running.Add(-1)
			time.Sleep(600 * time.Millisecond)
			return []byte(`{"id":"1","title":"x","webpage_url":"https://soundcloud.com/a/b"}`), nil
		}
		service := NewService(ServiceConfig{Providers: []Provider{provider}})
		for range 3 * DefaultYouTubeMusicMetadataEnrichmentConcurrency {
			go func() {
				if got := service.UploadAccess(t.Context(), "https://soundcloud.com/a/b"); got != AccessOpen {
					t.Errorf("access = %v", got)
				}
			}()
		}
		synctest.Wait()
		if got := running.Load(); got != DefaultYouTubeMusicMetadataEnrichmentConcurrency {
			t.Errorf("%d reads at once", got)
		}
		time.Sleep(uploadReadTimeout)
		synctest.Wait()
		if most.Load() > DefaultYouTubeMusicMetadataEnrichmentConcurrency {
			t.Errorf("up to %d reads at once", most.Load())
		}
	})
}
