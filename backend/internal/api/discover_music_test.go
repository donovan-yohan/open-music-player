package api

import (
	"context"
	"errors"
	"slices"
	"testing"
	"testing/synctest"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
)

// One refusal says little: MusicBrainz sheds load in bursts. Until it has
// answered something, it's worth asking again.
func TestLiveMusicAsksAgainUntilSomethingArrives(t *testing.T) {
	busy, broken := musicbrainz.ErrCatalogBusy, errors.New("malformed")
	for _, tt := range []struct {
		name    string
		replies []error // the last one repeats
		kinds   []string
		took    time.Duration
		failed  bool
		partial bool
	}{
		{"answered at once", []error{nil}, []string{"song", "artist", "album"}, 0, false, false},
		{"busy, then answered", []error{busy, busy, nil}, []string{"song", "song", "song", "artist", "album"}, 2 * busyPause, false, false},
		{"busy once something arrived", []error{nil, busy}, []string{"song", "artist"}, 0, false, true},
		{"another failure, then busy, then answered", []error{broken, busy, nil}, []string{"song", "artist", "artist", "album"}, busyPause, false, true},
		{"busy throughout", []error{busy}, []string{"song"}, liveMusicBudget, true, false},
	} {
		t.Run(tt.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				var asked []string
				h := NewCatalogHandlers(CatalogOptions{Repository: db.NewCatalogRepository(nil), LiveMusic: func(_ context.Context, kind, _, _ string) ([]catalog.Record, error) {
					asked = append(asked, kind)
					return nil, tt.replies[min(len(asked), len(tt.replies))-1]
				}})
				start := time.Now()
				page, err := h.liveMusic(t.Context(), uuid.New(), catalog.Search{Text: "brand new", Limit: 20})
				if tt.failed { // the last pause and the budget end together
					if tries := int(liveMusicBudget / busyPause); len(asked) < tries || len(asked) > tries+1 {
						t.Errorf("asked %d times", len(asked))
					}
					asked = slices.Compact(asked)
				}
				if (err != nil) != tt.failed || page.Partial != tt.partial || !slices.Equal(asked, tt.kinds) || time.Since(start) != tt.took {
					t.Fatalf("%+v, %v after %v, asked %v", page, err, time.Since(start), asked)
				}
			})
		})
	}
}
