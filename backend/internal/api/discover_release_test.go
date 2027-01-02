package api

import (
	"context"
	"errors"
	"testing"
	"testing/synctest"
	"time"

	"github.com/openmusicplayer/backend/internal/musicbrainz"
)

func TestWhileBusy(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
		defer cancel()
		broken := errors.New("malformed")
		for _, tt := range []struct {
			name    string
			replies []error // the last one repeats
			want    error
			reads   int
		}{
			{"answered", []error{nil}, nil, 1},
			{"busy, then answered", []error{musicbrainz.ErrCatalogBusy, musicbrainz.ErrCatalogBusy, nil}, nil, 3},
			{"another failure is final", []error{musicbrainz.ErrCatalogBusy, broken}, broken, 2},
			{"not found is final", []error{musicbrainz.ErrNotFound}, musicbrainz.ErrNotFound, 1},
		} {
			reads := 0
			_, err := whileBusy(ctx, func() (int, error) {
				reads++
				return 0, tt.replies[min(reads, len(tt.replies))-1]
			})
			if err != tt.want || reads != tt.reads {
				t.Errorf("%s: %v after %d reads, want %v after %d", tt.name, err, reads, tt.want, tt.reads)
			}
		}

		// A hold that outlasts the request is refused at once every time. The
		// wait ends with the request and doesn't spin.
		start, reads := time.Now(), 0
		limited, stop := context.WithTimeout(t.Context(), 5*time.Second)
		defer stop()
		_, err := whileBusy(limited, func() (int, error) { reads++; return 0, musicbrainz.ErrCatalogBusy })
		if !errors.Is(err, musicbrainz.ErrCatalogBusy) || time.Since(start) != 5*time.Second || reads > 11 {
			t.Errorf("%v after %v and %d reads", err, time.Since(start), reads)
		}
	})
}
