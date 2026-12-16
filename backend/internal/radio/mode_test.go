package radio

import (
	"math"
	"slices"
	"testing"
)

func TestModeRequest(t *testing.T) {
	for _, mode := range []Mode{"", "Mix", "playlist ", "other"} {
		if _, err := NewModeRequest([]int64{1}, nil, 1, mode); err != ErrInvalidRequest {
			t.Errorf("mode %q: %v", mode, err)
		}
	}
	if _, err := NewModeRequest([]int64{0}, nil, 1, Mix); err != ErrInvalidRequest {
		t.Errorf("invalid seed: %v", err)
	}
	for mode, version := range map[Mode]string{Playlist: "owned-radio-playlist-v2", Mix: "owned-radio-mix-v2"} {
		r, err := NewModeRequest([]int64{8, 2, 8}, []int64{7}, 3, mode)
		if err != nil || r.Mode() != mode || r.Version() != version || r.Limit() != 3 ||
			!slices.Equal(r.Seeds(), []int64{8, 2}) || !slices.Equal(r.Exclusions(), []int64{7}) {
			t.Errorf("%q: %+v %v, version %q", mode, r, err, r.Version())
		}
	}
}

func checkMatches(t *testing.T, mode Mode, seeds []Seed, candidates []Candidate, ids []int64, reasons ...Reason) {
	t.Helper()
	r, err := NewModeRequest([]int64{101, 102, 103}, []int64{104}, MaxLimit, mode)
	if err != nil {
		t.Fatal(err)
	}
	for range 2 {
		got := r.Matches(seeds, candidates)
		var gotIDs []int64
		var gotReasons []Reason
		for _, m := range got {
			gotIDs = append(gotIDs, m.Candidate.ID)
			gotReasons = append(gotReasons, m.Reason)
		}
		if !slices.Equal(gotIDs, ids) || !slices.Equal(gotReasons, reasons) {
			t.Fatalf("%s: got %v %v, want %v %v", mode, gotIDs, gotReasons, ids, reasons)
		}
		slices.Reverse(candidates)
	}
}

func TestModeWinnersAndExclusions(t *testing.T) {
	anchor := Features{Artist: "A", BPM: 120, Camelot: "8A", Vibe: &Vibe{}}
	seeds := []Seed{{Features: anchor}}
	candidates := []Candidate{
		{ID: 101, Features: anchor}, {ID: 102, Features: anchor}, {ID: 104, Features: anchor},
		{ID: 1, Features: Features{Artist: "A"}},
		{ID: 2, Features: Features{Artist: "B", Vibe: &Vibe{}, BPM: 140}},
		{ID: 3, Features: Features{Camelot: "8A", BPM: 120}},
		{ID: 4, Features: Features{Favorite: true, Plays: 1000000}},
	}
	checkMatches(t, Playlist, seeds, candidates, []int64{2, 1, 3}, SimilarVibe, SameArtist, HarmonicTempo)
	checkMatches(t, Mix, seeds, candidates, []int64{3}, HarmonicTempo)
}

func TestMixNeedsCurrentDirectTempo(t *testing.T) {
	current := Seed{Features: Features{Artist: "A", BPM: 120, Camelot: "8B"}}
	older := Seed{Position: 1, Features: Features{BPM: 140}}
	candidates := []Candidate{
		{ID: 1, Features: Features{Artist: "A", BPM: 140}},
		{ID: 2, Features: Features{Artist: "A", BPM: 60}},
		{ID: 3, Features: Features{BPM: 240}},
		{ID: 4, Features: Features{BPM: 114}},
		{ID: 5, Features: Features{BPM: 126, Camelot: "8B"}},
		{ID: 6, Features: Features{BPM: 126.001, Camelot: "8B"}},
		{ID: 7, Features: Features{BPM: 113.999}},
		{ID: 8, Features: Features{BPM: math.NaN()}},
		{ID: 9, Features: Features{BPM: 120, Camelot: "9A"}},
	}
	checkMatches(t, Mix, []Seed{older, current}, candidates, []int64{9, 5, 4}, CloseTempo, HarmonicTempo, CloseTempo)
	checkMatches(t, Mix, []Seed{older}, candidates, nil)
	checkMatches(t, Playlist, []Seed{older}, candidates, []int64{1}, CloseTempo)
	for _, invalid := range []float64{0, 29, 301, math.NaN(), math.Inf(1)} {
		current.Features.BPM = invalid
		checkMatches(t, Mix, []Seed{current, older}, candidates, nil)
	}
}

func TestMixSoundOutweighsKeyAndMissingIsNeutral(t *testing.T) {
	seeds := []Seed{{Features: Features{BPM: 100, Camelot: "7A", Mode: "major", Vibe: &Vibe{}}}}
	candidates := []Candidate{
		{ID: 1, Features: Features{BPM: 100, Camelot: "7A", Vibe: &Vibe{1, 1, 1, 1, 1}}},
		{ID: 2, Features: Features{BPM: 100, Camelot: "7B", Mode: "minor"}},
		{ID: 3, Features: Features{BPM: 100, Mode: "minor"}},
		{ID: 4, Features: Features{BPM: 100, Camelot: "7A"}},
		{ID: 5, Features: Features{BPM: 104, Camelot: "2B", Vibe: &Vibe{}}},
		{ID: 6, Features: Features{BPM: 100, Vibe: &Vibe{0.7, 0.7, 0.7, 0.7, 0.7}}},
	}
	checkMatches(t, Mix, seeds, candidates, []int64{5, 4, 3, 2, 6, 1}, SimilarVibe, HarmonicTempo, CloseTempo, CloseTempo, CloseTempo, HarmonicTempo)
}

func TestPlaylistNeedsEvidenceBeforePersonalBoost(t *testing.T) {
	seeds := []Seed{{Features: Features{Artist: "A", Vibe: &Vibe{}}}}
	candidates := []Candidate{
		{ID: 1, Features: Features{Artist: "A"}},
		{ID: 2, Features: Features{Artist: "A", Plays: 3}},
		{ID: 3, Features: Features{Artist: "A", Plays: 100000}},
		{ID: 4, Features: Features{Artist: "A", Favorite: true}},
		{ID: 5, Features: Features{Vibe: &Vibe{}}},
		{ID: 6, Features: Features{Vibe: &Vibe{Energy: math.NaN()}}},
		{ID: 7, Features: Features{Vibe: &Vibe{Valence: -0.01}}},
		{ID: 8, Features: Features{Vibe: &Vibe{Danceability: 1.1}}},
		{ID: 9, Features: Features{Favorite: true, Plays: 100000}},
		{ID: 10, Features: Features{Vibe: &Vibe{Instrumentalness: 1}}},
	}
	checkMatches(t, Playlist, seeds, candidates, []int64{5, 4, 2, 3, 1}, SimilarVibe, SameArtist, SameArtist, SameArtist, SameArtist)
	seeds[0].Features.Vibe = nil
	checkMatches(t, Playlist, seeds, candidates, []int64{4, 2, 3, 1}, SameArtist, SameArtist, SameArtist, SameArtist)
}

func TestPlaylistRepresentsTheGroupNotJustTheLastSong(t *testing.T) {
	quiet := Features{Vibe: &Vibe{Energy: .1, Acousticness: .9}, BPM: 98}
	loud := Features{Vibe: &Vibe{Energy: .9, Acousticness: .1}, BPM: 128}
	seeds := []Seed{{Features: loud}, {Position: 1, Features: quiet}, {Position: 2, Features: quiet}}
	pool := []Candidate{{ID: 1, Features: loud}, {ID: 2, Features: quiet}}
	checkMatches(t, Playlist, seeds, pool, []int64{2, 1}, SimilarVibe, SimilarVibe)
	checkMatches(t, Mix, seeds, pool, []int64{1}, SimilarVibe)
}

func TestPlaylistTasteOutweighsTempoForEqualVibe(t *testing.T) {
	anchor := Features{Vibe: &Vibe{Energy: .6}, BPM: 120}
	liked := Features{Vibe: anchor.Vibe, Favorite: true, Plays: 1, BPM: 90}
	pool := []Candidate{{ID: 1, Features: anchor}, {ID: 2, Features: liked}}
	var seeds []Seed
	for i := range MaxSeeds {
		seeds = append(seeds, Seed{Position: i, Features: anchor})
		checkMatches(t, Playlist, seeds, pool, []int64{2, 1}, SimilarVibe, SimilarVibe)
	}
}

func TestBothModesUseRecentHistoryBeyondAnchor(t *testing.T) {
	left, right := &Vibe{Energy: 0.5}, &Vibe{Valence: 0.5}
	seeds := []Seed{
		{Position: 2, Features: Features{Vibe: left}},
		{Position: 0, Features: Features{BPM: 120, Vibe: &Vibe{}}},
		{Position: 1, Features: Features{Vibe: right}},
	}
	candidates := []Candidate{
		{ID: 1, Features: Features{BPM: 120, Vibe: left}},
		{ID: 2, Features: Features{BPM: 120, Vibe: right}},
	}
	for _, mode := range []Mode{Playlist, Mix} {
		checkMatches(t, mode, seeds, candidates, []int64{2, 1}, SimilarVibe, SimilarVibe)
		seeds[0].Position, seeds[2].Position = 1, 2
		checkMatches(t, mode, seeds, candidates, []int64{1, 2}, SimilarVibe, SimilarVibe)
		seeds[0].Position, seeds[2].Position = 2, 1
	}
}

func TestModesRankBeforeProbingAndAfterAvailabilityFilter(t *testing.T) {
	anchor := Features{BPM: 120, Camelot: "3B", Vibe: &Vibe{}}
	seeds := []Seed{{Features: anchor}}
	window := make([]Candidate, CandidateLimit+1)
	for i := range window {
		window[i] = Candidate{ID: int64(1000 + i), Features: Features{BPM: 124, Camelot: "3B"}}
	}
	window[CandidateLimit-1] = Candidate{ID: 2000, Features: anchor}
	window[CandidateLimit] = Candidate{ID: 1, Features: anchor}
	legacy, err := NewRequest([]int64{101}, nil, 2)
	if err != nil || legacy.Mode() != "" || legacy.Version() != "owned-radio-v1" {
		t.Fatalf("legacy request: %+v %v", legacy, err)
	}
	old := legacy.Matches(seeds, window)
	if len(old) != ProbeLimit || old[0].Candidate.ID != 1000 || !slices.Equal(old, MatchCandidates(seeds, window)) {
		t.Fatal("legacy first-match probe window changed")
	}
	for _, mode := range []Mode{Playlist, Mix} {
		r, err := NewModeRequest([]int64{101}, nil, 2, mode)
		if err != nil {
			t.Fatal(err)
		}
		matches := r.Matches(seeds, window)
		if len(matches) != ProbeLimit || matches[0].Candidate.ID != 2000 || matches[ProbeLimit-1].Candidate.ID != 1030 {
			t.Fatalf("%s: wrong bounded probe order", mode)
		}
		available := []Match{matches[3], matches[2], matches[0]}
		got := Rank(available, r.Limit())
		if len(got) != 2 || got[0].Candidate.ID != 2000 || got[1].Candidate.ID != 1001 {
			t.Fatalf("%s: wrong final rank %v", mode, got)
		}
	}
}
