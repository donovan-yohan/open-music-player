package radio

import (
	"math"
	"testing"
)

func TestMixPrefersTransitionOverKey(t *testing.T) {
	low, near, high := 0.0, .08, .9
	anchor := Features{BPM: 120, Camelot: "8A", Genre: " Deep  House ", LocalEnergy: &low}
	seeds := []Seed{{Features: anchor}}
	pool := []Candidate{
		{ID: 1, Features: Features{BPM: 120, Camelot: "8A", Genre: "House", LocalEnergy: &high}},
		{ID: 2, Features: Features{BPM: 121, Camelot: "3B", Genre: "deep house", LocalEnergy: &near}},
		{ID: 3, Features: Features{BPM: 120, Camelot: "8A", LocalEnergy: &near}},
		{ID: 4, Features: Features{BPM: 126, Camelot: "8A", Genre: "deep house", LocalEnergy: &low}},
	}
	checkMatches(t, Mix, seeds, pool, []int64{2, 3, 4, 1}, CloseTempo, HarmonicTempo, HarmonicTempo, HarmonicTempo)
	checkMatches(t, Playlist, seeds, pool, []int64{1, 3, 2, 4}, HarmonicTempo, HarmonicTempo, CloseTempo, HarmonicTempo)
	legacy, err := NewRequest([]int64{101}, nil, 1)
	if err != nil {
		t.Fatal(err)
	}
	if got := Rank(legacy.Matches(seeds, pool), 1); len(got) != 1 || got[0].Candidate.ID != 1 {
		t.Fatalf("legacy ranking changed: %v", got)
	}
}

func TestMixKeyBreaksTiesButNotSmallRelativeTempoGaps(t *testing.T) {
	for _, bpm := range []float64{80, 160} {
		seeds := []Seed{{Features: Features{BPM: bpm, Camelot: "4A"}}}
		pool := []Candidate{
			{ID: 1, Features: Features{BPM: bpm * 1.001, Camelot: "4A"}},
			{ID: 2, Features: Features{BPM: bpm}},
			{ID: 3, Features: Features{BPM: bpm, Camelot: "4A"}},
		}
		checkMatches(t, Mix, seeds, pool, []int64{3, 2, 1}, HarmonicTempo, CloseTempo, HarmonicTempo)
	}
}

func TestMixCatalogEnergyBreaksEqualVibeDistance(t *testing.T) {
	seeds := []Seed{{Features: Features{BPM: 120, Camelot: "8A", Vibe: &Vibe{Energy: .8}}}}
	pool := []Candidate{
		{ID: 1, Features: Features{BPM: 120, Camelot: "8A", Vibe: &Vibe{Energy: .4}}},
		{ID: 2, Features: Features{BPM: 120, Vibe: &Vibe{Energy: .8, Valence: .4}}},
	}
	checkMatches(t, Mix, seeds, pool, []int64{2, 1}, SimilarVibe, HarmonicTempo)
}

func TestMixMissingEvidenceIsNeutral(t *testing.T) {
	zero, invalid, nan := 0.0, 1.01, math.NaN()
	seeds := []Seed{{Features: Features{BPM: 120, LocalEnergy: &zero, Genre: "Unknown"}}}
	pool := []Candidate{
		{ID: 1, Features: Features{BPM: 120}},
		{ID: 2, Features: Features{BPM: 120, Genre: "unknown", LocalEnergy: &invalid}},
		{ID: 3, Features: Features{BPM: 120, Genre: "  ", LocalEnergy: &nan}},
		{ID: 4, Features: Features{BPM: 120, Vibe: &Vibe{Energy: 0}}},
		{ID: 5, Features: Features{BPM: 120, LocalEnergy: &zero}},
	}
	checkMatches(t, Mix, seeds, pool, []int64{5, 1, 2, 3, 4}, CloseTempo, CloseTempo, CloseTempo, CloseTempo, CloseTempo)
}

func TestMixLiveTempoAndHistoryBeforeProbeLimit(t *testing.T) {
	r, err := NewModeRequest([]int64{101, 102, 103}, nil, 1, Mix)
	if err != nil {
		t.Fatal(err)
	}
	r, err = r.WithMixBPM(100)
	if err != nil {
		t.Fatal(err)
	}
	seeds := []Seed{
		{Position: 2, Features: Features{BPM: 106, Genre: "Jazz"}},
		{Position: 1, Features: Features{BPM: 106, Genre: "House"}},
		{Features: Features{BPM: 106, Camelot: "4A"}},
	}
	pool := make([]Candidate, CandidateLimit+1)
	for i := range pool {
		pool[i] = Candidate{ID: int64(1000 + i), Features: Features{BPM: 100, Camelot: "4A", Genre: "Jazz"}}
	}
	pool[0].Features.BPM = 105.001
	pool[0].Features.Genre = "House"
	pool[CandidateLimit-1].Features = Features{BPM: 100, Genre: "House"}
	pool[CandidateLimit] = Candidate{ID: 1, Features: Features{BPM: 100, Genre: "House", Camelot: "4A"}}
	if got := r.Matches(seeds, pool); len(got) != ProbeLimit || got[0].Candidate.ID != int64(1000+CandidateLimit-1) {
		t.Fatalf("history did not select last eligible row: %v", got)
	}
	if got := r.Matches(seeds[:2], pool); len(got) != 0 {
		t.Fatal("live tempo replaced missing anchor")
	}
	check := r.Matches(seeds, []Candidate{pool[0], {ID: 2, Features: Features{BPM: 105}}, {ID: 3, Features: Features{BPM: 106}}})
	if len(check) != 1 || check[0].Candidate.ID != 2 {
		t.Fatalf("wrong live tempo gate: %v", check)
	}
}
