package radio

import (
	"slices"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
)

func TestMixedProbeBudgetKeepsTheBestPageAndLibraryReserves(t *testing.T) {
	r, err := NewContextRequest(nil, nil, DefaultLimit, Playlist, Context{Kind: "library", Sources: "all"})
	if err != nil {
		t.Fatal(err)
	}
	var pool []Candidate
	for i := range ProbeLimit + 2 {
		pool = append(pool, Candidate{Features: Features{Preference: 100 - i}, Recording: &catalog.Entry{
			Identity: catalog.Identity{Kind: catalog.Song, MBID: uuid.NewString()}, SourceID: uuid.NewString(),
		}})
	}
	for i := range DefaultLimit {
		pool = append(pool, Candidate{ID: int64(i + 1)})
	}
	matches := r.Matches(nil, pool)
	if len(matches) != ProbeLimit {
		t.Fatalf("checked %d matches outside the probe budget", len(matches))
	}
	var reserve []Match
	for _, m := range matches {
		if m.Candidate.Recording == nil {
			reserve = append(reserve, m)
		}
	}
	if len(reserve) != DefaultLimit {
		t.Fatalf("if the catalog fails, only %d saved options remain", len(reserve))
	}
	for i, m := range Rank(matches, DefaultLimit) {
		if m.Candidate.Recording != pool[i].Recording {
			t.Fatalf("a reserve displaced a higher ranked choice at position %d", i)
		}
	}
}

func TestContextBeforeProfileEvenInMix(t *testing.T) {
	seeds := []Seed{{Features: Features{Genre: "jazz", BPM: 120}}, {Position: 1, Features: Features{Genre: "Jazz"}}}
	pool := []Candidate{
		{ID: 1, Features: Features{Genre: "metal", Favorite: true, Preference: 100, BPM: 120, Plays: 99}},
		{ID: 2, Features: Features{Genre: "Jazz", BPM: 125}},
		{ID: 3, Features: Features{Genre: "metal", BPM: 90, Preference: 80}},
		{ID: 4, Features: Features{Genre: "Jazz", BPM: 125, Preference: 100}},
		{ID: 5, Features: Features{Genre: "Jazz", BPM: 80}},
	}
	for _, mode := range []Mode{Playlist, Mix} {
		r, err := NewContextRequest(nil, nil, 5, mode, Context{Kind: "playlist", PlaylistID: 99, Sources: "all"})
		if err != nil {
			t.Fatal(err)
		}
		matches := r.Matches(seeds, pool)
		var ids []int64
		for _, match := range matches {
			ids = append(ids, match.Candidate.ID)
		}
		expected := []int64{4, 2, 5, 1, 3}
		if mode == Mix {
			expected = []int64{4, 2, 1}
		}
		if !slices.Equal(ids, expected) {
			t.Fatalf("%s: got %v, want %v", mode, ids, expected)
		}
	}
}

func TestPersonalShuffleIsVariedAndStableWithinAPage(t *testing.T) {
	var pool []Candidate
	for i, artist := range []string{"A", "A", "A", "B", "C", "D"} {
		pool = append(pool, Candidate{ID: int64(i + 1), Artist: artist, Features: Features{Artist: artist, Preference: 60}})
	}
	read := func(variation int32) []int64 {
		r, err := NewContextRequest(nil, nil, 5, Playlist, Context{Kind: "library", Sources: "all", Variation: variation})
		if err != nil {
			t.Fatal(err)
		}
		var ids []int64
		seen := map[string]bool{}
		for i, row := range Rank(r.Matches(nil, pool), 5) {
			if i < 4 && seen[row.Candidate.Artist] {
				t.Fatal("artist repeated before exploring eligible artists")
			}
			seen[row.Candidate.Artist] = true
			ids = append(ids, row.Candidate.ID)
		}
		if len(ids) != 5 {
			t.Fatalf("empty personal shuffle: %v", ids)
		}
		return ids
	}
	first := read(1)
	slices.Reverse(pool)
	if !slices.Equal(first, read(1)) {
		t.Fatal("order changed inside a page")
	}
	for i := int32(2); i <= 8; i++ {
		if !slices.Equal(first, read(i)) {
			return
		}
	}
	t.Fatal("refresh never varied the order")
}

func TestContextRecordingIdentitiesAreNotTrackIDs(t *testing.T) {
	const copyID = "528a3c21-5571-49b8-8254-e8e385175a79"
	const recordingID = "14c5af54-36f4-4a19-81a7-4f02747472cf"
	row := Candidate{Recording: &catalog.Entry{Identity: catalog.Identity{Kind: catalog.Song, MBID: recordingID}, SourceID: copyID}, Features: Features{Preference: 95}}
	for _, sources := range []string{"library", "catalog", "all"} {
		for _, exclude := range [][]string{nil, {recordingID}} {
			c := Context{Kind: "library", Sources: sources, ExcludeMBIDs: exclude}
			r, err := NewContextRequest(nil, nil, 2, Playlist, c)
			if err != nil {
				t.Fatal(err)
			}
			rows := r.Matches(nil, []Candidate{row, row, {ID: 1, Features: Features{Preference: 90}}})
			var owned, streams int
			for _, m := range rows {
				if m.Candidate.Recording == nil {
					owned++
				} else {
					streams++
				}
			}
			if (owned == 1) != (sources != "catalog") || (streams == 1) != (sources != "library" && len(exclude) == 0) || streams > 1 {
				t.Fatalf("wrong admission for %+v: %v", c, rows)
			}
		}
	}
}

func TestContextUsesTasteBeforeUnrelatedTempo(t *testing.T) {
	seeds := []Seed{{Features: Features{Genre: "Jazz", BPM: 120}}}
	pool := []Candidate{
		{ID: 1, Features: Features{Genre: "Metal", BPM: 120}},
		{ID: 2, Features: Features{Genre: "Soul", Preference: 60, BPM: 90}},
		{ID: 3, Features: Features{Genre: "Jazz", BPM: 100}},
	}
	for _, mode := range []Mode{Playlist, Mix} {
		r, err := NewContextRequest(nil, nil, 3, mode, Context{Kind: "playlist", PlaylistID: 35, Sources: "all"})
		if err != nil {
			t.Fatal(err)
		}
		var ids []int64
		for _, m := range r.Matches(seeds, pool) {
			ids = append(ids, m.Candidate.ID)
		}
		want := []int64{3, 2, 1}
		if mode == Mix {
			want = []int64{1}
		}
		if !slices.Equal(ids, want) {
			t.Fatalf("%s: got %v, expected %v", mode, ids, want)
		}
	}
}

func TestContextReservesDistinctSongsBeforeAlternateCopies(t *testing.T) {
	recording := uuid.NewString()
	var pool []Candidate
	for i := range ProbeLimit + 1 {
		pool = append(pool, Candidate{ID: int64(i + 1), RecordingMBID: recording, Features: Features{Favorite: true}})
	}
	for i := range MaxLimit {
		pool = append(pool, Candidate{ID: int64(i + 100), RecordingMBID: uuid.NewString()})
	}
	for _, sources := range []string{"all", "library"} {
		r, err := NewContextRequest(nil, nil, MaxLimit, Playlist, Context{Kind: "library", Sources: sources})
		if err != nil {
			t.Fatal(err)
		}
		probes := r.Matches(nil, pool)
		if len(probes) != ProbeLimit || probes[0].Candidate.ID != 1 {
			t.Fatalf("unexpected %s probe window: %d", sources, len(probes))
		}
		// Missing the first copy must still leave a unique full page.
		page := Rank(probes[1:], MaxLimit)
		if len(page) != MaxLimit || page[0].Candidate.ID != 2 || page[1].Candidate.ID != 100 {
			t.Fatalf("alternate copies crowded out the %s page", sources)
		}
	}
}
