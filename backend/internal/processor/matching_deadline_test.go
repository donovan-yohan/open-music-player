package processor

import (
	"context"
	"errors"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/download"
	"github.com/openmusicplayer/backend/internal/matcher"
)

type stalledMatcher struct {
	fakeMetadataMatcher
	cancel context.CancelFunc
}

func (m *stalledMatcher) Match(ctx context.Context, _ matcher.TrackMetadata) (*matcher.MatchOutput, error) {
	m.matchCalls++
	if m.cancel != nil {
		m.cancel()
	}
	<-ctx.Done()
	return nil, ctx.Err()
}

func TestImportMatching(t *testing.T) {
	for _, tc := range []struct {
		name      string
		remaining time.Duration
		jobErr    error
		calls     int
	}{
		{"stalled provider", 8 * time.Second, nil, 1},
		{"only time for attachment", time.Second, nil, 0},
		{"job canceled during match", 8 * time.Second, context.Canceled, 1},
		{"job expired before match", 8 * time.Second, context.DeadlineExceeded, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				database, fakeSQL := newProcessorSQLFake(t)
				p := New(&ProcessorConfig{TrackRepo: db.NewTrackRepository(database), LibraryRepo: db.NewLibraryRepository(database), Storage: &fakeObjectStorage{}})
				ctx, cancel := context.WithTimeout(context.Background(), tc.remaining)
				defer cancel()
				m := &stalledMatcher{}
				if tc.jobErr == context.Canceled {
					m.cancel = cancel
				}
				p.matcher = m
				job := &download.DownloadJob{ID: "match", UserID: uuid.NewString(), URL: "fixture://match", SourceType: "fixture", Title: "Fixture", Artist: "Artist"}
				err := p.Process(ctx, job, func(progress int) {
					if progress == 65 && tc.jobErr == context.DeadlineExceeded {
						time.Sleep(tc.remaining)
					}
					if progress >= 80 && ctx.Err() != nil {
						t.Errorf("continued to %d after %v", progress, ctx.Err())
					}
				})
				inserted := strings.Contains(strings.Join(fakeSQL.queries, "\n"), "INSERT INTO user_library")
				if m.matchCalls != tc.calls {
					t.Errorf("match calls = %d, want %d", m.matchCalls, tc.calls)
				}
				if tc.jobErr != nil {
					if !errors.Is(err, tc.jobErr) || inserted {
						t.Fatalf("canceled job: err=%v inserted=%v", err, inserted)
					}
					return
				}
				if err != nil || !inserted || ctx.Err() != nil {
					t.Fatalf("library attachment: err=%v inserted=%v job=%v", err, inserted, ctx.Err())
				}
				deadline, _ := ctx.Deadline()
				if left := time.Until(deadline); left < min(tc.remaining, 5*time.Second) {
					t.Fatalf("only %v left for attachment", left)
				}
			})
		})
	}
}
