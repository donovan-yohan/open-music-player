package radio

import (
	"errors"
	"slices"

	"github.com/openmusicplayer/backend/internal/catalog"
)

var ErrInvalidRequest = errors.New("invalid radio recommendation request")

// Mode is empty only for legacy requests.
type Mode string

const (
	Playlist Mode = "playlist"
	Mix      Mode = "mix"
)

// Context is how the listener started the music, not which scoring mode or
// audio sources they chose. A playlist is resolved from its private membership.
type Context struct {
	Kind         string
	PlaylistID   int64
	SeedMBID     string
	Sources      string
	ExcludeMBIDs []string
	Variation    int32
	Offset       int
}

func (c Context) valid(seeds []int64) bool {
	if c.Sources != "library" && c.Sources != "all" && c.Sources != "catalog" || c.Variation < 0 || len(c.ExcludeMBIDs) > 32 {
		return false
	}
	if c.Offset < 0 || c.Offset > 2*CandidateLimit {
		return false
	}
	for _, id := range c.ExcludeMBIDs {
		if !catalog.ValidID(id) {
			return false
		}
	}
	switch c.Kind {
	case "library":
		return c.PlaylistID == 0 && c.SeedMBID == ""
	case "playlist":
		return c.PlaylistID > 0 && c.SeedMBID == "" && len(seeds) == 0
	case "song":
		return c.PlaylistID == 0 && ((len(seeds) > 0 && c.SeedMBID == "") || (len(seeds) == 0 && catalog.ValidID(c.SeedMBID)))
	}
	return false
}

// Request can only be constructed with positive, bounded IDs and an explicit
// valid result limit. Its zero value is not a valid request.
type Request struct {
	seeds, exclusions []int64
	limit             int
	mode              Mode
	mixBPM            float64
	context           Context
}

// WithMixBPM changes the transition target for this request only.
func (r Request) WithMixBPM(bpm float64) (Request, error) {
	if r.mode != Mix || !validBPM(bpm) {
		return Request{}, ErrInvalidRequest
	}
	r.mixBPM = bpm
	return r, nil
}

func NewModeRequest(seeds, exclusions []int64, limit int, mode Mode) (Request, error) {
	if mode != Playlist && mode != Mix {
		return Request{}, ErrInvalidRequest
	}
	r, err := NewRequest(seeds, exclusions, limit)
	if err != nil {
		return Request{}, err
	}
	r.mode = mode
	return r, nil
}

func NewContextRequest(seeds, exclusions []int64, limit int, mode Mode, c Context) (Request, error) {
	if (mode != Playlist && mode != Mix) || !c.valid(seeds) {
		return Request{}, ErrInvalidRequest
	}
	r, err := boundedRequest(seeds, exclusions, limit)
	if err != nil {
		return Request{}, err
	}
	c.ExcludeMBIDs = slices.Clone(c.ExcludeMBIDs)
	r.context = c
	r.mode = mode
	return r, nil
}

func (r Request) Context() Context {
	c := r.context
	c.ExcludeMBIDs = slices.Clone(c.ExcludeMBIDs)
	return c
}

func NewRequest(seeds, exclusions []int64, limit int) (Request, error) {
	if len(seeds) == 0 {
		return Request{}, ErrInvalidRequest
	}
	return boundedRequest(seeds, exclusions, limit)
}

func boundedRequest(seeds, exclusions []int64, limit int) (Request, error) {
	if len(seeds) > MaxSeeds || len(exclusions) > MaxExclusions || limit < 1 || limit > MaxLimit {
		return Request{}, ErrInvalidRequest
	}
	out := Request{seeds: make([]int64, 0, len(seeds)), exclusions: make([]int64, 0, len(exclusions)), limit: limit}
	for _, id := range seeds {
		if id <= 0 {
			return Request{}, ErrInvalidRequest
		}
		if !slices.Contains(out.seeds, id) {
			out.seeds = append(out.seeds, id)
		}
	}
	for _, id := range exclusions {
		if id <= 0 {
			return Request{}, ErrInvalidRequest
		}
		if !slices.Contains(out.exclusions, id) {
			out.exclusions = append(out.exclusions, id)
		}
	}
	return out, nil
}

func (r Request) Seeds() []int64      { return slices.Clone(r.seeds) }
func (r Request) Exclusions() []int64 { return slices.Clone(r.exclusions) }
func (r Request) Limit() int          { return r.limit }
func (r Request) Mode() Mode          { return r.mode }

func (r Request) Version() string {
	if r.context.Kind != "" {
		return "context-radio-v3"
	}
	if r.mode == "" {
		return Version
	}
	return "owned-radio-" + string(r.mode) + "-v2"
}
