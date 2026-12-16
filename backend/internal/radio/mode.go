package radio

import (
	"math"
	"slices"
)

// Matches ranks the whole bounded v2 window before spending any audio probes.
// Rank uses the same ordering after the caller drops unavailable tracks.
func (r Request) Matches(seeds []Seed, candidates []Candidate) []Match {
	if r.mode == "" {
		return MatchCandidates(seeds, candidates)
	}
	seeds = seeds[:min(len(seeds), MaxSeeds)]
	candidates = candidates[:min(len(candidates), CandidateLimit)]
	matches := make([]Match, 0, len(candidates))
	for _, c := range candidates {
		if slices.Contains(r.seeds, c.ID) || slices.Contains(r.exclusions, c.ID) {
			continue
		}
		score, reason := r.score(seeds, c.Features)
		if reason != "" {
			matches = append(matches, Match{Candidate: c, Reason: reason, strength: score})
		}
	}
	slices.SortFunc(matches, compareMatches)
	return matches[:min(len(matches), ProbeLimit)]
}

func (r Request) score(seeds []Seed, c Features) (float64, Reason) {
	mode := r.mode
	var score, strongest, playlistWeight float64
	var reason Reason
	for _, seed := range seeds {
		if seed.Position < 0 || seed.Position >= MaxSeeds {
			continue
		}
		// A playlist should reflect its group even if it ends on an outlier.
		// In a mix each step back halves the weight of earlier tracks.
		weight := math.Pow(.85, float64(seed.Position))
		if mode == Mix {
			weight = math.Ldexp(1, -seed.Position)
		}
		s := seed.Features
		vibe, similar := vibeScore(c.Vibe, s.Vibe)
		score += weight * vibe
		if mode == Mix {
			if seed.Position != 0 {
				continue
			}
			if r.mixBPM != 0 {
				s.BPM = r.mixBPM
			}
			transition, why := mixTransition(c, s, similar)
			if why == "" {
				return 0, ""
			}
			score += transition
			reason = why
			continue
		}

		// Explain the strongest individual playlist signal, but rank by the
		// weighted mean so extra seeds don't dilute personal preferences.
		playlistWeight += weight
		if similar && weight*vibe > strongest {
			strongest, reason = weight*vibe, SimilarVibe
		}
		if sameArtist(c, s) {
			score += weight * 18
			if weight*18 > strongest {
				strongest, reason = weight*18, SameArtist
			}
		}
		if delta, close := closeTempo(c, s); close {
			// Even a perfect tempo match should not outweigh a favorite
			// with the same sound just because the tempos differ.
			tempo := 3 - 1.5*delta/(s.BPM*0.05)
			why := CloseTempo
			if sameCamelot(c, s) {
				tempo++
				why = HarmonicTempo
			}
			score += weight * tempo
			if weight*tempo > strongest {
				strongest, reason = weight*tempo, why
			}
		}
	}
	if mode == Playlist && reason != "" {
		score /= playlistWeight
		if c.Favorite {
			score += 4
		}
		// Kept in any playlist counts once. Don't interpret a lone skip
		// as dislike, or let repeated skips erase a strong sonic match.
		if c.InPlaylist {
			score += 2
		}
		if c.Skips >= 2 && c.Skips > c.Plays {
			score -= 2
		}
		score += float64(min(3, max(0, c.Plays)))
	}
	return score, reason
}

func mixTransition(c, anchor Features, similar bool) (float64, Reason) {
	delta, close := closeTempo(c, anchor)
	if !close {
		return 0, ""
	}
	score := 30 * (1 - delta/(anchor.BPM*0.05))
	if sameCamelot(c, anchor) {
		return score + 1, HarmonicTempo
	}
	if mode := keyMode(c); mode != "" && mode == keyMode(anchor) {
		score += 0.5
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
func vibeScore(a, b *Vibe) (float64, bool) {
	if a == nil || b == nil {
		return 0, false
	}
	axes := [][2]float64{
		{a.Energy, b.Energy}, {a.Valence, b.Valence}, {a.Danceability, b.Danceability},
		{a.Acousticness, b.Acousticness}, {a.Instrumentalness, b.Instrumentalness},
	}
	var sum float64
	for _, pair := range axes {
		x, y := pair[0], pair[1]
		if !(x >= 0 && x <= 1 && y >= 0 && y <= 1) {
			return 0, false
		}
		sum += (x - y) * (x - y)
	}
	distance := math.Sqrt(sum / float64(len(axes)))
	return 60 * (1 - 2*distance), distance <= 0.30
}
