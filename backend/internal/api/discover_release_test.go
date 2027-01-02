package api

import (
	"context"
	"errors"
	"slices"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"github.com/openmusicplayer/backend/internal/musicbrainz"
)

// A bubble's clock only moves past channels of its own.
func ownBusyTurn(t *testing.T) {
	shared := busyTurn
	busyTurn = make(chan struct{}, 1)
	t.Cleanup(func() { busyTurn = shared })
}

func TestWhileBusyTakesTurns(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ownBusyTurn(t)
		ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
		defer cancel()
		const pages = 4
		var reads [pages]int
		var asking, most int
		var mu sync.Mutex
		var wg sync.WaitGroup
		for i := range pages {
			wg.Go(func() {
				_, err := whileBusy(ctx, func() (int, error) {
					mu.Lock()
					reads[i]++
					if reads[i] > 1 {
						asking++
						most = max(most, asking)
					}
					mu.Unlock()
					time.Sleep(time.Second)
					mu.Lock()
					defer mu.Unlock()
					if reads[i] > 1 {
						asking--
					}
					return 0, musicbrainz.ErrCatalogBusy
				})
				if !errors.Is(err, musicbrainz.ErrCatalogBusy) {
					t.Errorf("page %d: %v", i, err)
				}
			})
		}
		wg.Wait()
		// Nine seconds after the first refusals, at a second and a half each.
		if most != 1 || slices.Min(reads[:]) < 2 || slices.Max(reads[:]) > 3 {
			t.Errorf("reads %v, %d at once; want every page to get turns, one at a time", reads, most)
		}
	})
}

func TestWhileBusy(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ownBusyTurn(t)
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
