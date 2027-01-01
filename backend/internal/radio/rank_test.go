package radio

import (
	"slices"
	"testing"

	"github.com/google/uuid"
)

func TestRankUsesPositiveEvidenceAndRecentSeedOrder(t *testing.T) {
	seeds := []Seed{
		{Position: 0, Features: Features{Artist: "First", BPM: 120, Camelot: "8A"}},
		{Position: 1, Features: Features{Artist: "Second", BPM: 100, Camelot: "9B"}},
	}
	candidates := []Candidate{
		{ID: 7, Features: Features{Artist: "Unrelated"}},
		{ID: 5, Features: Features{Artist: " SECOND "}},
		{ID: 4, Features: Features{Artist: "first"}},
		{ID: 3, Features: Features{BPM: 101, Camelot: "9B"}},
		{ID: 20, Features: Features{BPM: 126, Camelot: "8A"}},
		{ID: 2, Features: Features{BPM: 120, Camelot: "7A"}},
		{ID: 6, Features: Features{BPM: 126.01, Camelot: "8A"}},
		{ID: 11, Features: Features{BPM: 122, Camelot: "8A"}},
		{ID: 9, Features: Features{BPM: 122, Camelot: "8A"}},
	}
	want := []int64{9, 11, 20, 3, 4, 5}
	for range 3 {
		got := Rank(MatchCandidates(seeds, candidates), 10)
		var ids []int64
		for i, m := range got {
			ids = append(ids, m.Candidate.ID)
			reason := HarmonicTempo
			if i >= 4 {
				reason = SameArtist
			}
			if m.Reason != reason {
				t.Fatalf("track %d reason = %q, want %q", m.Candidate.ID, m.Reason, reason)
			}
		}
		if !slices.Equal(ids, want) {
			t.Fatalf("ranked tracks = %v, want %v", ids, want)
		}
		slices.Reverse(candidates)
	}
}

func TestContextArtistCredit(t *testing.T) {
	a, b := uuid.New(), uuid.New()
	duet := Features{Artist: "Shared"}
	duet.AddRecordingArtists([]string{b.String(), a.String()})
	other := Features{Artist: "Alias"}
	other.AddRecordingArtists([]string{uuid.NewString(), a.String()})
	for _, tc := range []struct {
		left, right Features
		want        bool
	}{
		{duet, other, true},
		{duet, Features{VerifiedArtistID: b}, true},
		{duet, Features{Artist: "Shared", VerifiedArtistID: uuid.New()}, false},
		{Features{Artist: "Café group"}, Features{Artist: "CAFE\u0301 \u00a0Group", VerifiedArtistID: a}, true},
		{Features{Artist: "Café group", VerifiedArtistID: b}, Features{Artist: "CAFE\u0301 \u00a0Group", VerifiedArtistID: a}, false},
		{Features{Artist: "Unknown Artist", VerifiedArtistID: a}, Features{Artist: "Alias", VerifiedArtistID: a}, true},
		{Features{Artist: "Unknown\u00a0 Artist"}, Features{Artist: "UNKNOWN\u00a0 ARTIST"}, false},
		{Features{Artist: "Various   Artists"}, Features{Artist: "Various Artists", VerifiedArtistID: a}, false},
		{Features{Artist: "Cafe group"}, Features{Artist: "Café group"}, false},
	} {
		for range 2 {
			candidate := tc.left
			candidate.ConsiderPlaylist([]PlaylistGroup{{Features: tc.right, Songs: 1}})
			if sameArtist(tc.left, tc.right) != tc.want || (candidate.artistSongs > 0) != tc.want {
				t.Errorf("artist match for %q and %q: want %t", tc.left.Artist, tc.right.Artist, tc.want)
			}
			tc.left, tc.right = tc.right, tc.left
		}
	}
}

func TestRankRejectsFalseArtistAndInvalidAnalysisEvidence(t *testing.T) {
	a, b := uuid.New(), uuid.New()
	for _, c := range []struct {
		name            string
		seed, candidate Features
		want            Reason
	}{
		{"known different artist IDs", Features{Artist: "Same", VerifiedArtistID: a}, Features{Artist: "Same", VerifiedArtistID: b}, ""},
		{"verified artist aliases", Features{Artist: "First", VerifiedArtistID: a}, Features{Artist: "Also First", VerifiedArtistID: a}, SameArtist},
		{"unverified artist fallback", Features{Artist: " Équinoxe "}, Features{Artist: "équinoxe"}, SameArtist},
		{"placeholder", Features{Artist: "unknown artist"}, Features{Artist: "Unknown Artist"}, ""},
		{"empty artist", Features{Artist: " "}, Features{}, ""},
		{"invalid key", Features{BPM: 120, Camelot: "00B"}, Features{BPM: 120, Camelot: "00B"}, ""},
		{"invalid tempo", Features{BPM: 0, Camelot: "8A"}, Features{BPM: 0, Camelot: "8A"}, ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			matches := MatchCandidates([]Seed{{Features: c.seed}}, []Candidate{{ID: 1, Features: c.candidate}})
			var got Reason
			if len(matches) == 1 {
				got = matches[0].Reason
			}
			if got != c.want {
				t.Fatalf("reason = %q, want %q", got, c.want)
			}
		})
	}
}
