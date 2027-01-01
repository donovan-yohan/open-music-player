// Package radio owns the bounded, read-only similar-track ranking policy.
package radio

import (
	"cmp"
	"math"
	"slices"
	"strings"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/taste"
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
	YourTaste     Reason = "your_taste"
	RelatedSong   Reason = "related_song"
	NewRelease    Reason = "new_release"
)

// Vibe contains five unit-interval measurements. A nil *Vibe means unknown.
type Vibe struct {
	Energy, Valence, Danceability, Acousticness, Instrumentalness float64
}

type Features struct {
	Artist           string
	Genre            string
	LocalEnergy      *float64      // analyzed RMS energy, not on the catalog Vibe scale
	Preference       int           // listener affinity, never an audio entitlement
	LibraryMatch     bool          // taste evidence, independent of playback source
	Connections      [MaxSeeds]int // verified relationships by original seed position
	RecentRelease    bool
	VerifiedArtistID uuid.UUID
	otherArtists     *[]uuid.UUID // immutable after construction; keep Match comparable
	BPM              float64
	Camelot          string
	Vibe             *Vibe
	Mode             string // major/minor fallback when local Camelot is unavailable
	Favorite         bool
	Plays            int // non-skipped plays by this listener
	Skips            int
	InPlaylist       bool
	artistSongs      int
	genreSongs       int
}

// PlaylistGroup includes songs outside the eight full analysis samples.
type PlaylistGroup struct {
	Features Features
	Songs    int
}

func (f *Features) ConsiderPlaylist(groups []PlaylistGroup) {
	f.artistSongs, f.genreSongs = 0, 0
	genre := mixGenre(f.Genre)
	for _, group := range groups {
		if sameArtist(*f, group.Features) {
			f.artistSongs += group.Songs
		}
		if genre != "" && genre == mixGenre(group.Features.Genre) {
			f.genreSongs += group.Songs
		}
	}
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
	Recording            *catalog.Entry  // unsaved recording, not a Library track
	Proposal             *catalog.Record // metadata only until the ranked page is admitted
	StreamSize           int64
	RecordingMBID        string // verified identity, also for owned copies
	MembershipRevision   string
	SourceRevision       string
	Features             Features
}

type Match struct {
	Candidate     Candidate
	Reason        Reason
	tier, round   int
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
	// Only collapse alternate owned copies after storage and membership
	// checks. A missing preferred object must not hide a playable recording.
	seen := make(map[string]bool)
	matches = slices.DeleteFunc(matches, func(m Match) bool {
		id := m.Candidate.recordingID()
		if id == "" {
			return false
		}
		duplicate := seen[id]
		seen[id] = true
		return duplicate
	})
	return matches[:min(len(matches), max(0, min(limit, MaxLimit)))]
}

func compareMatches(a, b Match) int {
	if x := cmp.Or(cmp.Compare(b.tier, a.tier), cmp.Compare(a.round, b.round), cmp.Compare(b.strength, a.strength)); x != 0 {
		return x
	}
	if x := cmp.Compare(a.position, b.position); x != 0 {
		return x
	}
	if x := cmp.Compare(a.tempoDistance, b.tempoDistance); x != 0 {
		return x
	}
	return cmp.Or(cmp.Compare(a.Candidate.ID, b.Candidate.ID), strings.Compare(a.Candidate.recordingID(), b.Candidate.recordingID()))
}

func (c Candidate) recordingID() string {
	if c.Recording != nil {
		return c.Recording.MBID
	}
	return c.RecordingMBID
}

// ArtistPlaceholders is shared by candidate retrieval and the final score.
func ArtistPlaceholders() []string {
	return []string{"", "unknown", "unknown artist", "various artists", "[unknown]"}
}

// ArtistCredit is the fallback key when at least one artist lacks an ID.
// An empty key is never evidence, even against another empty key.
func ArtistCredit(raw string) string {
	key := taste.Key(raw)
	if slices.Contains(ArtistPlaceholders(), key) {
		return ""
	}
	return key
}

// AddRecordingArtists keeps a verified track credit alongside every credit
// on its eligible catalog link. A collaboration still counts as one match.
func (f *Features) AddRecordingArtists(ids []string) {
	var others []uuid.UUID
	if f.otherArtists != nil {
		others = slices.Clone(*f.otherArtists)
	}
	for _, raw := range ids {
		id, err := uuid.Parse(raw)
		if err != nil || id == uuid.Nil || id.String() != raw || id == f.VerifiedArtistID {
			continue
		}
		if f.VerifiedArtistID == uuid.Nil {
			f.VerifiedArtistID = id
		} else {
			others = append(others, id)
		}
	}
	if len(others) > 0 {
		f.otherArtists = &others
	}
}

func (f Features) VerifiedArtists(yield func(uuid.UUID) bool) {
	if f.VerifiedArtistID == uuid.Nil || !yield(f.VerifiedArtistID) || f.otherArtists == nil {
		return
	}
	for _, id := range *f.otherArtists {
		if !yield(id) {
			return
		}
	}
}

func sameArtist(a, b Features) bool {
	if a.VerifiedArtistID != uuid.Nil && b.VerifiedArtistID != uuid.Nil {
		for id := range a.VerifiedArtists {
			if id == b.VerifiedArtistID || (b.otherArtists != nil && slices.Contains(*b.otherArtists, id)) {
				return true
			}
		}
		return false
	}
	name := ArtistCredit(a.Artist)
	return name != "" && name == ArtistCredit(b.Artist)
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
