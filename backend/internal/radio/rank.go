// Package radio owns the bounded, read-only similar-track ranking policy.
package radio

import (
	"cmp"
	"math"
	"slices"
	"strings"

	"github.com/google/uuid"
)

const (
	Version        = "owned-radio-v1"
	MaxSeeds       = 8
	MaxExclusions  = 128
	DefaultLimit   = 5
	MaxLimit       = 10
	CandidateLimit = 256
	ProbeLimit     = 32
)

type Reason string

const (
	HarmonicTempo Reason = "harmonic_tempo"
	SameArtist    Reason = "same_artist"
	SimilarVibe   Reason = "similar_vibe"
	CloseTempo    Reason = "close_tempo"
)

// Vibe contains five unit-interval measurements. A nil *Vibe means unknown.
type Vibe struct {
	Energy, Valence, Danceability, Acousticness, Instrumentalness float64
}

type Features struct {
	Artist           string
	Genre            string
	LocalEnergy      *float64 // analyzed RMS energy, not on the catalog Vibe scale
	Preference       int      // imported affinity; cannot qualify a seeded radio match
	VerifiedArtistID uuid.UUID
	BPM              float64
	Camelot          string
	Vibe             *Vibe
	Mode             string // major/minor fallback when local Camelot is unavailable
	Favorite         bool
	Plays            int // non-skipped plays by this listener
	Skips            int
	InPlaylist       bool
}

type Seed struct {
	Position int
	Features Features
}

type Candidate struct {
	ID                   int64
	Title, Artist, Album string
	DurationMs           int
	StorageKey           string
	MembershipRevision   string
	SourceRevision       string
	Features             Features
}

type Match struct {
	Candidate     Candidate
	Reason        Reason
	strength      float64
	position      int
	tempoDistance float64
}

// MatchCandidates keeps the first ProbeLimit positive matches in the repository's
// deterministic window order. Computing evidence does not rank or confer availability.
func MatchCandidates(seeds []Seed, candidates []Candidate) []Match {
	matches := make([]Match, 0, ProbeLimit)
	for _, c := range candidates[:min(len(candidates), CandidateLimit)] {
		var best Match
		for _, seed := range seeds[:min(len(seeds), MaxSeeds)] {
			m := Match{Candidate: c, position: seed.Position}
			if sameArtist(c.Features, seed.Features) {
				m.Reason, m.strength = SameArtist, 1
			}
			if distance, ok := harmonicTempo(c.Features, seed.Features); ok {
				m.Reason, m.strength, m.tempoDistance = HarmonicTempo, m.strength+2, distance
			}
			if m.strength > 0 && (best.strength == 0 || compareMatches(m, best) < 0) {
				best = m
			}
		}
		if best.strength > 0 {
			matches = append(matches, best)
			if len(matches) == ProbeLimit {
				break
			}
		}
	}
	return matches
}

// Rank orders only candidates whose stored audio has been confirmed by the caller.
func Rank(matches []Match, limit int) []Match {
	slices.SortFunc(matches, compareMatches)
	return matches[:min(len(matches), max(0, min(limit, MaxLimit)))]
}

func compareMatches(a, b Match) int {
	if x := cmp.Compare(b.strength, a.strength); x != 0 {
		return x
	}
	if x := cmp.Compare(a.position, b.position); x != 0 {
		return x
	}
	if x := cmp.Compare(a.tempoDistance, b.tempoDistance); x != 0 {
		return x
	}
	return cmp.Compare(a.Candidate.ID, b.Candidate.ID)
}

func sameArtist(a, b Features) bool {
	if a.VerifiedArtistID != uuid.Nil && b.VerifiedArtistID != uuid.Nil {
		return a.VerifiedArtistID == b.VerifiedArtistID
	}
	name := strings.TrimSpace(a.Artist)
	switch strings.ToLower(name) {
	case "", "unknown", "unknown artist", "various artists", "[unknown]":
		return false
	}
	return strings.EqualFold(name, strings.TrimSpace(b.Artist))
}

func sameCamelot(candidate, seed Features) bool {
	return validCamelot(seed.Camelot) && candidate.Camelot == seed.Camelot
}

func harmonicTempo(candidate, seed Features) (float64, bool) {
	if !sameCamelot(candidate, seed) {
		return 0, false
	}
	return closeTempo(candidate, seed)
}

func closeTempo(candidate, seed Features) (float64, bool) {
	if !validBPM(seed.BPM) || !validBPM(candidate.BPM) {
		return 0, false
	}
	delta := math.Abs(candidate.BPM - seed.BPM)
	return delta, delta <= seed.BPM*0.05
}

func validBPM(value float64) bool { return value >= 30 && value <= 300 }

func validCamelot(value string) bool {
	if len(value) != 2 && len(value) != 3 {
		return false
	}
	if k := value[len(value)-1]; k != 'A' && k != 'B' {
		return false
	}
	if len(value) == 2 {
		return value[0] >= '1' && value[0] <= '9'
	}
	return value[0] == '1' && value[1] >= '0' && value[1] <= '2'
}
