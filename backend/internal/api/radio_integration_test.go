package api

import (
	"context"
	"fmt"
	"slices"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/radio"
)

func TestRadioOwnedCandidatesPostgres(t *testing.T) {
	database, _ := newPlaylistMixTestDB(t)
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	if err := database.CheckDatabaseNotProtected(ctx); err != nil {
		t.Fatal(err)
	}
	seed := newRadioSeed(t, database, ctx)
	owner := seedMixUser(t, database, "radio-owner@example.invalid")
	other := seedMixUser(t, database, "radio-other@example.invalid")
	anchor := seed(owner, "anchor", "A", "radio/anchor", 180000, 120)
	older := seed(owner, "older", "B", "radio/older", 180000, 108)
	owned := seed(owner, "owned", "C", "radio/owned", 180000, 122)
	ownPending := seed(owner, "no duration", "A", "radio/unknown-duration", nil, 120)
	ownBlank := seed(owner, "blank key", "A", "  \t", 180000, 120)
	foreign := seed(other, "foreign", "A", "radio/foreign", 180000, 120)
	queued := seed(owner, "queued", "A", "radio/queued", 180000, 120)

	repo := db.NewLibraryRepository(database)
	request, err := radio.NewRequest([]int64{anchor, foreign, older, anchor}, []int64{queued}, 2)
	if err != nil {
		t.Fatal(err)
	}
	seeds, candidates, err := repo.RadioCandidates(ctx, owner, request)
	if err != nil {
		t.Fatal(err)
	}
	if len(seeds) != 2 || seeds[0].Position != 0 || seeds[0].Features.BPM != 120 || seeds[1].Position != 2 || seeds[1].Features.BPM != 108 {
		t.Fatalf("wrong admitted seed order: %+v", seeds)
	}
	if len(candidates) != 1 || candidates[0].ID != owned {
		t.Fatalf("wrong candidates %+v, want only %d (not %d/%d/%d/%d)", candidates, owned, ownPending, ownBlank, foreign, queued)
	}
	matches := radio.MatchCandidates(seeds, candidates)
	if len(matches) != 1 || matches[0].Reason != radio.HarmonicTempo {
		t.Fatalf("wrong positive match: %+v", matches)
	}
	if got, err := repo.CurrentRadioCandidates(ctx, owner, matches); err != nil || !got[owned] {
		t.Fatalf("current match=%v, err=%v", got, err)
	}
	// A same-ID remove/add is not the membership instance whose media was checked.
	if err := repo.RemoveTrackFromLibrary(ctx, owner, owned); err != nil {
		t.Fatal(err)
	}
	if _, err := repo.AddTrackToLibrary(ctx, owner, owned); err != nil {
		t.Fatal(err)
	}
	if got, err := repo.CurrentRadioCandidates(ctx, owner, matches); err != nil || len(got) != 0 {
		t.Fatalf("stale match=%v, err=%v", got, err)
	}
	seeds, candidates, err = repo.RadioCandidates(ctx, owner, request)
	if err != nil {
		t.Fatal(err)
	}
	matches = radio.MatchCandidates(seeds, candidates)
	if len(matches) != 1 {
		t.Fatalf("fresh membership should re-admit: %v", matches)
	}
	for _, key := range []string{"radio/replacement", "radio/owned"} {
		if _, err := database.ExecContext(ctx, `UPDATE tracks SET storage_key=$1 WHERE id=$2`, key, owned); err != nil {
			t.Fatal(err)
		}
	}
	if got, err := repo.CurrentRadioCandidates(ctx, owner, matches); err != nil || len(got) != 0 {
		t.Fatalf("same-key source replacement was re-admitted: %v, err=%v", got, err)
	}
	request, err = radio.NewRequest([]int64{foreign}, nil, 1)
	if err != nil {
		t.Fatal(err)
	}
	if s, c, e := repo.RadioCandidates(ctx, owner, request); e != nil || len(s) != 0 || len(c) != 0 {
		t.Fatalf("foreign seed produced evidence or candidates: %v %v %v", s, c, e)
	}
}

func TestRadioFeatureWindowPostgres(t *testing.T) {
	database, _ := newPlaylistMixTestDB(t)
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	if err := database.CheckDatabaseNotProtected(ctx); err != nil {
		t.Fatal(err)
	}
	seed := newRadioSeed(t, database, ctx)
	owner := seedMixUser(t, database, "radio-budget@example.invalid")
	anchor := seed(owner, "anchor", "A", "radio/anchor", 180000, 0)
	// The most recent excluded and unsignable rows are deliberately abundant.
	// Neither filter can be moved after the 256-row feature window.
	if _, err := database.ExecContext(ctx, `WITH rows AS (
		INSERT INTO tracks (identity_hash,title,artist,duration_ms,storage_key)
		SELECT 'budget-'||i, 'song-'||i, 'A', 180000,
		CASE WHEN i <= $2 THEN 'radio/budget-'||i ELSE '   ' END
		FROM generate_series(1, $2::integer+280) AS i RETURNING id)
		INSERT INTO user_library(user_id,track_id) SELECT $1,id FROM rows`, owner, radio.CandidateLimit+20); err != nil {
		t.Fatal(err)
	}
	req, err := radio.NewRequest([]int64{anchor}, []int64{anchor + int64(radio.CandidateLimit+20)}, radio.MaxLimit)
	if err != nil {
		t.Fatal(err)
	}
	seeds, candidates, err := db.NewLibraryRepository(database).RadioCandidates(ctx, owner, req)
	if err != nil {
		t.Fatal(err)
	}
	if len(candidates) != radio.CandidateLimit || candidates[0].ID != anchor+int64(radio.CandidateLimit+19) {
		t.Fatalf("unexpected stable feature window size=%d, first=%v", len(candidates), candidates[:min(len(candidates), 1)])
	}
	matches := radio.MatchCandidates(seeds, candidates)
	if len(matches) != radio.ProbeLimit {
		t.Fatalf("probe cohort = %d", len(matches))
	}
	want := make([]int64, radio.MaxLimit)
	for i := range want {
		want[i] = anchor + int64(radio.CandidateLimit+20-radio.ProbeLimit+i)
	}
	var got []int64
	for _, m := range radio.Rank(matches, req.Limit()) {
		got = append(got, m.Candidate.ID)
	}
	if !slices.Equal(got, want) {
		t.Fatalf("bounded rank = %v, want %v", got, want)
	}
}

func newRadioSeed(t *testing.T, database *db.DB, ctx context.Context) func(uuid.UUID, string, string, any, any, float64) int64 {
	t.Helper()
	return func(owner uuid.UUID, title, artist string, key, duration any, bpm float64) int64 {
		t.Helper()
		var id int64
		if err := database.QueryRowContext(ctx, `INSERT INTO tracks (identity_hash,title,artist,duration_ms,storage_key,file_size_bytes)
			VALUES ($1,$2,$3,$4,$5,4096) RETURNING id`, uuid.NewString(), title, artist, duration, key).Scan(&id); err != nil {
			t.Fatal(err)
		}
		if _, err := database.ExecContext(ctx, `INSERT INTO user_library (user_id,track_id) VALUES ($1,$2)`, owner, id); err != nil {
			t.Fatal(err)
		}
		if bpm > 0 {
			summary := fmt.Sprintf(`{"bpm":{"value":%g},"camelot":{"value":"8A"}}`, bpm)
			if _, err := database.ExecContext(ctx, `INSERT INTO track_analysis(track_id,status,summary_json) VALUES ($1,'analyzed',$2)`, id, summary); err != nil {
				t.Fatal(err)
			}
		}
		return id
	}
}
