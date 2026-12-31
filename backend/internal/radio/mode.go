package radio

import (
	"math"
	"math/rand/v2"
	"slices"
	"strings"

	"github.com/openmusicplayer/backend/internal/catalog"
)

// Matches ranks both sources before spending the shared audio probe budget.
func (r Request) Matches(seeds []Seed, candidates []Candidate) []Match {
	if r.mode == "" {
		return MatchCandidates(seeds, candidates)
	}
	seeds = seeds[:min(len(seeds), MaxSeeds)]
	matches := make([]Match, 0, min(2*CandidateLimit, len(candidates)))
	var owned, streams int
	for _, c := range candidates {
		if c.Recording == nil {
			owned++
			if owned > CandidateLimit || r.context.Sources == "catalog" || c.ID <= 0 || slices.Contains(r.seeds, c.ID) || slices.Contains(r.exclusions, c.ID) {
				continue
			}
		} else {
			streams++
			eligible := catalog.ValidID(c.Recording.SourceID)
			if c.Proposal != nil {
				eligible = c.Recording.SourceID == "" && c.Proposal.Kind == catalog.Song && c.Proposal.MBID == c.Recording.MBID
			}
			if streams > CandidateLimit || r.context.Kind == "" || r.context.Sources == "library" || c.ID != 0 || c.Recording.TrackID != 0 ||
				c.Recording.Kind != catalog.Song || !eligible || !catalog.ValidID(c.Recording.MBID) {
				continue
			}
		}
		if id := c.recordingID(); id != "" && (id == r.context.SeedMBID || slices.Contains(r.context.ExcludeMBIDs, id)) {
			continue
		}
		m := r.score(seeds, c)
		if m.Reason != "" {
			matches = append(matches, m)
		}
	}
	if r.context.Kind != "" {
		matches = r.variety(matches)
		// Advance across ranked candidates, not storage probes. A large window
		// must cost no more object reads than the first page.
		if skip := r.context.Offset; skip > 0 {
			slices.SortFunc(matches, compareMatches)
			matches = matches[min(skip, len(matches)):]
		}
	}
	return r.probes(matches)
}

// Within the fixed probe budget, reserve a page of each kind in case
// the other source disappears. Rank the confirmed copies together as usual.
func (r Request) probes(matches []Match) []Match {
	if r.context.Kind == "" || len(matches) <= ProbeLimit {
		return strongest(matches)
	}
	slices.SortFunc(matches, compareMatches)
	reserved, rest := make([]Match, 0, ProbeLimit), matches[:0]
	counts := map[bool]int{}
	seen := make(map[string]bool)
	for _, m := range matches {
		stream := m.Candidate.Recording != nil
		id := m.Candidate.recordingID()
		if counts[stream] < r.limit && (id == "" || !seen[id]) {
			seen[id] = true
			reserved = append(reserved, m)
			counts[stream]++
		} else {
			rest = append(rest, m)
		}
	}
	return strongest(append(reserved, rest[:ProbeLimit-len(reserved)]...))
}

// The same request always gives the same page, independent of SQL or storage
// completion order. A refresh can reorder nearby choices, not cross tiers.
func (r Request) variety(matches []Match) []Match {
	slices.SortFunc(matches, compareMatches)
	if r.context.Variation != 0 {
		dice := rand.New(rand.NewPCG(uint64(r.context.Variation), 0))
		spread := 3.0
		if r.context.Kind == "library" {
			spread = 10
		}
		for i := range matches {
			matches[i].strength += spread * dice.Float64()
		}
		slices.SortFunc(matches, compareMatches)
	}
	first := make(map[string]int)
	artists, releases := map[string]int{}, map[string]int{}
	out := matches[:0]
	for _, m := range matches {
		c := m.Candidate
		if id := c.recordingID(); id != "" {
			if i, ok := first[id]; ok {
				// Distinct Library tracks can hold different copies of one
				// recording. Probe alternates without counting another artist turn.
				if c.Recording == nil && out[i].Candidate.Recording == nil && c.ID != out[i].Candidate.ID {
					m.round = out[i].round
					out = append(out, m)
				}
				continue
			}
			first[id] = len(out)
		}
		// Let another artist or album through before returning to a deep
		// discography. A weaker tier still cannot displace a playlist match.
		if artist := strings.ToLower(strings.TrimSpace(c.Features.Artist)); artist != "" {
			m.round = artists[artist]
			artists[artist]++
		}
		if album := strings.ToLower(strings.TrimSpace(c.Album)); album != "" {
			m.round = max(m.round, releases[album])
			releases[album]++
		}
		out = append(out, m)
	}
	return out
}

// StarterMatches is for choosing the first track, before a radio seed exists.
// This legacy shelf has no continuation or transition contract.
func StarterMatches(candidates []Candidate) []Match {
	var matches []Match
	for _, c := range candidates[:min(len(candidates), CandidateLimit)] {
		if c.Features.Preference > 0 {
			matches = append(matches, Match{Candidate: c, strength: float64(c.Features.Preference)})
		}
	}
	return strongest(matches)
}

func strongest(matches []Match) []Match {
	slices.SortFunc(matches, compareMatches)
	return matches[:min(len(matches), ProbeLimit)]
}

// score builds one similarity and taste score. Mix additionally requires a
// direct transition from the actual anchor; older seeds cannot authorize it.
func (r Request) score(seeds []Seed, candidate Candidate) Match {
	c := candidate.Features
	m := Match{Candidate: candidate}
	var totalWeight, best, transition, connection float64
	var transitionReason, connectionReason Reason
	var contextual bool
	for _, seed := range seeds {
		if seed.Position < 0 || seed.Position >= MaxSeeds {
			continue
		}
		weight := math.Pow(.85, float64(seed.Position))
		if r.context.Kind == "playlist" {
			weight = 1 // an outlier at the end must not replace the group
		} else if r.mode == Mix || r.context.Kind == "song" {
			weight = math.Ldexp(1, -seed.Position)
		}
		rank := c.Connections[seed.Position]
		if points := weight * float64(rank); points > connection {
			connection, connectionReason = points, RelatedSong
			if rank == 3 {
				connectionReason = SameArtist
			}
		}
		s := seed.Features
		vibe, similar, measured := vibeScore(c.Vibe, s.Vibe)
		if r.mode == Mix && seed.Position == 0 {
			if r.mixBPM != 0 {
				s.BPM = r.mixBPM
			}
			transition, transitionReason = mixTransition(c, s, similar)
		}
		totalWeight += weight
		add := func(points float64, why Reason) {
			m.strength += weight * points
			if why == "" {
				return
			}
			if why != CloseTempo && why != HarmonicTempo {
				contextual = true
			}
			if weight*points > best {
				best, m.Reason = weight*points, why
			}
		}
		if r.mode == Mix {
			vibe /= 2
			if measured {
				add(5*(1-2*math.Abs(c.Vibe.Energy-s.Vibe.Energy)), "")
			}
		}
		if similar {
			add(vibe, SimilarVibe)
		} else {
			add(vibe, "")
		}
		if sameArtist(c, s) {
			add(18, SameArtist)
		}
		if r.mode == Mix || r.context.Kind != "" {
			if genre := mixGenre(s.Genre); genre != "" && genre == mixGenre(c.Genre) {
				add(10, SimilarVibe)
			}
			// RMS energy and catalog energy have different scales.
			if a, b := c.LocalEnergy, s.LocalEnergy; !measured && a != nil && b != nil && *a >= 0 && *a <= 1 && *b >= 0 && *b <= 1 {
				add(16*(1-2*math.Abs(*a-*b)), "")
			}
		}
		if delta, close := closeTempo(c, s); close && r.mode != Mix {
			tempo := 3 - 1.5*delta/(s.BPM*.05)
			if sameCamelot(c, s) {
				add(tempo+1, HarmonicTempo)
			} else {
				add(tempo, CloseTempo)
			}
		}
	}
	if totalWeight > 0 {
		m.strength /= totalWeight
	}
	if c.artistSongs > 0 || c.genreSongs > 0 {
		contextual = true
		m.strength += float64(3*min(4, c.artistSongs) + min(6, c.genreSongs))
		if c.artistSongs > 0 {
			m.Reason = SameArtist
		} else {
			m.Reason = SimilarVibe
		}
	}
	if connection > 0 {
		contextual = true
		m.strength += connection * 6
		m.Reason = connectionReason
	}
	personal := personalScore(c)
	m.strength += personal
	if r.mode == Mix {
		if transitionReason == "" {
			return Match{}
		}
		m.Reason = transitionReason
		m.strength += transition
	}
	if r.context.Kind == "" {
		return m
	}
	// Playlist and song suggestions exhaust real context matches before
	// filling gaps from the account. Library radio instead explores taste
	// across artists, including saved songs on a cold start.
	switch {
	case r.context.Kind == "library":
		if m.Reason == "" && personal <= 0 {
			if candidate.Recording != nil {
				return Match{}
			}
		} else {
			m.tier = 1
		}
		if m.Reason == "" {
			m.Reason = YourTaste
		}
		m.strength += 2 * personal
	case contextual:
		m.tier = 2
	case r.mode == Mix:
		m.tier = 1
	case personal > 0 && (c.Preference > 0 || c.Favorite || c.Plays > 0):
		// In Song similarity, a familiar artist comes before a track
		// whose only connection is that it happens to be the same speed.
		m.tier = 1
		if m.Reason == "" {
			m.Reason = YourTaste
		}
	}
	if c.RecentRelease && m.Reason != "" && (contextual || personal > 0) {
		m.strength += 2
		if r.mode != Mix {
			m.Reason = NewRelease
		}
	}
	return m
}

func personalScore(c Features) float64 {
	score := 3 * float64(min(100, max(0, c.Preference))) / 100
	if c.Favorite {
		score += 4
	}
	if c.InPlaylist {
		score += 2
	}
	if c.Skips >= 2 && c.Skips > c.Plays {
		score -= 2
	}
	return score + float64(min(3, max(0, c.Plays)))
}

// GenrePlaceholders must not displace useful matches in the bounded shortlist.
func GenrePlaceholders() []string {
	return []string{"", "unknown", "unknown genre", "[unknown]", "none", "n/a", "other", "-"}
}

func mixGenre(raw string) string {
	genre := strings.ToLower(strings.Join(strings.Fields(raw), " "))
	if slices.Contains(GenrePlaceholders(), genre) {
		return ""
	}
	return genre
}

func mixTransition(c, anchor Features, similar bool) (float64, Reason) {
	delta, close := closeTempo(c, anchor)
	if !close {
		return 0, ""
	}
	score := 30 * (1 - delta/(anchor.BPM*0.05))
	if sameCamelot(c, anchor) {
		return score + .25, HarmonicTempo
	}
	if mode := keyMode(c); mode != "" && mode == keyMode(anchor) {
		score += .125
	}
	if similar {
		return score, SimilarVibe
	}
	return score, CloseTempo
}

// A is minor and B is major. Catalog mode never overrides a usable local key.
func keyMode(f Features) string {
	if validCamelot(f.Camelot) {
		if f.Camelot[len(f.Camelot)-1] == 'A' {
			return "minor"
		}
		return "major"
	}
	if f.Mode == "major" || f.Mode == "minor" {
		return f.Mode
	}
	return ""
}

// RMS distance gives a large disagreement on one axis more impact than a
// small difference on every axis. Unknown vectors supply no evidence either way.
func vibeScore(a, b *Vibe) (score float64, similar, measured bool) {
	if a == nil || b == nil {
		return 0, false, false
	}
	axes := [][2]float64{
		{a.Energy, b.Energy}, {a.Valence, b.Valence}, {a.Danceability, b.Danceability},
		{a.Acousticness, b.Acousticness}, {a.Instrumentalness, b.Instrumentalness},
	}
	var sum float64
	for _, pair := range axes {
		x, y := pair[0], pair[1]
		if !(x >= 0 && x <= 1 && y >= 0 && y <= 1) {
			return 0, false, false
		}
		sum += (x - y) * (x - y)
	}
	distance := math.Sqrt(sum / float64(len(axes)))
	return 60 * (1 - 2*distance), distance <= 0.30, true
}
