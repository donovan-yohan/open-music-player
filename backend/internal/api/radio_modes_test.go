package api

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/radio"
	"github.com/openmusicplayer/backend/internal/reccobeats"
	"github.com/openmusicplayer/backend/internal/storage"
)

type radioFixtureCatalog map[string]string

func (c radioFixtureCatalog) Lookup(id, title, artist string, duration int) (reccobeats.Profile, bool) {
	p := reccobeats.Profile{BPM: 121, Mode: "major", Energy: .85, Valence: .65, Danceability: .75, Acousticness: .1, Instrumentalness: .2}
	if title == "Near" {
		p.Energy, p.Valence, p.Danceability, p.Acousticness, p.Instrumentalness = .15, .2, .25, .9, .95
	}
	return p, c[id] == title+"/"+artist && duration == 180000
}

type radioPresentAudio struct{}

func (radioPresentAudio) StatObject(context.Context, string) (*storage.ObjectInfo, error) {
	return &storage.ObjectInfo{Size: 4096}, nil
}

func TestRadioModesPostgres(t *testing.T) {
	database, _ := newPlaylistMixTestDB(t)
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	if err := database.CheckDatabaseNotProtected(ctx); err != nil {
		t.Fatal(err)
	}
	write := func(query string, args ...any) {
		t.Helper()
		if _, err := database.ExecContext(ctx, query, args...); err != nil {
			t.Fatal(err)
		}
	}
	owner := seedMixUser(t, database, "modes@example.invalid")
	other := seedMixUser(t, database, "other-modes@example.invalid")
	seed := newRadioSeed(t, database, ctx)
	anchor := seed(owner, "Anchor", "One", "radio/anchor", 180000, 155)
	peer := seed(owner, "Peer", "Two", "radio/peer", 180000, 90)
	liked := seed(owner, "Liked", "Three", "radio/liked", 180000, 90)
	near := seed(owner, "Near", "Four", "radio/near", 180000, 0)
	foreign := seed(other, "Foreign", "One", "radio/foreign", 180000, 120)
	unverified := seed(owner, "Unverified", "Five", "radio/unverified", 180000, 0)
	edited := seed(owner, "Edited", "Six", "radio/edited", 180000, 0)
	var private int64
	privateID := uuid.NewString()
	if err := database.QueryRowContext(ctx, `INSERT INTO tracks(identity_hash,title,artist,private_owner_id,source_file_hash,file_size_bytes,storage_key,duration_ms,mb_recording_id,mb_verified)
		VALUES ($1,'Private','Seven',$2,'sha256:' || repeat('a',64),4096,'radio/private',180000,$3,true) RETURNING id`, uuid.NewString(), owner, privateID).Scan(&private); err != nil {
		t.Fatal(err)
	}
	write(`INSERT INTO user_library(user_id,track_id) VALUES ($1,$2)`, owner, private)
	catalog := radioFixtureCatalog{privateID: "Private/Seven"}
	for id, canonical := range map[int64]string{anchor: "Anchor/One", peer: "Peer/Two", liked: "Liked/Three", near: "Near/Four", unverified: "Unverified/Five", edited: "Edited/Six"} {
		mbid := uuid.NewString()
		catalog[mbid] = canonical
		write(`UPDATE tracks SET mb_recording_id=$1,mb_verified=$2,metadata_user_edited=$3 WHERE id=$4`, mbid, id != unverified, id == edited, id)
	}
	write(`UPDATE track_analysis SET overrides_json='{"bpm":{"value":120}}' WHERE track_id=$1`, anchor)
	write(`INSERT INTO track_metadata_overrides(user_id,track_id,title,artist) VALUES ($1,$2,'My title','My artist')`, owner, near)
	write(`INSERT INTO track_favorites(user_id,track_id) VALUES ($1,$2),($3,$4)`, owner, liked, other, peer)
	write(`INSERT INTO play_events(user_id,track_id,skipped) VALUES ($1,$2,false),($1,$3,true),($4,$3,false)`, owner, liked, peer, other)
	library := db.NewLibraryRepository(database).WithRadioCatalog(catalog)
	request, err := radio.NewModeRequest([]int64{anchor}, nil, 5, radio.Playlist)
	if err != nil {
		t.Fatal(err)
	}
	seeds, candidates, err := library.RadioCandidates(ctx, owner, request)
	if err != nil || len(seeds) != 1 || len(candidates) != 6 {
		t.Fatalf("seed/candidate count %d/%d: %v", len(seeds), len(candidates), err)
	}
	if f := seeds[0].Features; f.BPM != 120 || f.Camelot != "8A" || f.Mode != "" || f.Vibe == nil {
		t.Fatalf("catalog displaced local analysis or correction: %+v", f)
	}
	for _, c := range candidates {
		f := c.Features
		if (c.ID == liked) != f.Favorite || (c.ID == liked && f.Plays != 1) || (c.ID != liked && f.Plays != 0) {
			t.Fatalf("incorrect account or skipped play evidence: %+v", c)
		}
		switch c.ID {
		case near:
			if c.Title != "My title" || c.Artist != "My artist" || f.BPM != 121 || f.Mode != "major" || f.Vibe == nil {
				t.Fatalf("canonical lookup or display projection lost: %+v", c)
			}
		case peer, liked:
			if f.BPM != 90 || f.Vibe == nil {
				t.Fatalf("local BPM or profile lost: %+v", c)
			}
		case unverified, edited, private:
			if f.Vibe != nil || f.BPM != 0 || f.Mode != "" {
				t.Fatalf("ineligible recording enriched: %+v", c)
			}
		default:
			t.Fatalf("unexpected candidate: %d", c.ID)
		}
	}

	s := newRadioWireServer(t, NewRadioHandlers(library, radioPresentAudio{}), nil)
	token := signNearbyTestToken(t, owner, radioFixtureSecret)
	for _, tc := range []struct {
		mode, seeds string
		winner      int64
		reason      string
	}{
		{"playlist", fmt.Sprint(anchor), liked, "similar_vibe"},
		{"mix", fmt.Sprint(anchor), near, "close_tempo"},
		{"mix", fmt.Sprintf("%d,%d", foreign, anchor), 0, ""},
	} {
		body := fmt.Sprintf(`{"seedTrackIds":[%s],"mode":%q,"limit":1}`, tc.seeds, tc.mode)
		status, _, raw := radioWirePost(t, s, radioRecommendationsPath, token, body)
		var out radioResponse
		if status != 200 || json.Unmarshal([]byte(raw), &out) != nil || out.AlgorithmVersion != "owned-radio-"+tc.mode+"-v2" || strings.Contains(raw, "energy") || strings.Contains(raw, "favorite") {
			t.Fatalf("unexpected %s response: %d %s", tc.mode, status, raw)
		}
		if tc.winner == 0 {
			if len(out.Recommendations) != 0 {
				t.Fatalf("replaced missing anchor with older seed: %s", raw)
			}
			continue
		}
		if len(out.Recommendations) != 1 || out.Recommendations[0].Track.ID != tc.winner || string(out.Recommendations[0].Reason) != tc.reason {
			t.Fatalf("%s wanted %d/%s: %s", tc.mode, tc.winner, tc.reason, raw)
		}
		if tc.mode == "mix" && out.Recommendations[0].BPM != 121 || tc.mode == "playlist" && strings.Contains(raw, `"bpm"`) {
			t.Fatalf("unexpected tempo projection: %s", raw)
		}
		t.Logf("%s winner: %s", tc.mode, raw)
	}
	// The existing continuation client must not pick up the new evidence.
	assertRadioWireIDs(t, s, token, fmt.Sprintf(`{"seedTrackIds":[%d]}`, anchor), nil, nil)

	// Equal-profile candidates: edits to existing choices must affect the
	// next browse without retaining a second, stale model of those choices.
	write(`DELETE FROM track_favorites WHERE user_id=$1`, owner)
	write(`DELETE FROM play_events WHERE user_id=$1`, owner)
	first := func(want int64) {
		t.Helper()
		body := fmt.Sprintf(`{"seedTrackIds":[%d],"mode":"playlist","limit":1}`, anchor)
		status, _, raw := radioWirePost(t, s, radioRecommendationsPath, token, body)
		var out radioResponse
		if status != 200 || json.Unmarshal([]byte(raw), &out) != nil || len(out.Recommendations) != 1 || out.Recommendations[0].Track.ID != want {
			t.Fatalf("want %d, got %d %s", want, status, raw)
		}
	}
	write(`INSERT INTO playlists(user_id,name) VALUES ($1,'Mine'), ($2,'Theirs')`, owner, other)
	write(`INSERT INTO playlist_tracks(playlist_id,track_id,position) SELECT id,$1,0 FROM playlists WHERE user_id=$2`, liked, other)
	first(peer)
	write(`INSERT INTO playlist_tracks(playlist_id,track_id,position) SELECT id,$1,0 FROM playlists WHERE user_id=$2`, liked, owner)
	first(liked)
	write(`DELETE FROM playlist_tracks WHERE playlist_id IN (SELECT id FROM playlists WHERE user_id=$1)`, owner)
	first(peer)
	skip := `INSERT INTO play_events(user_id,track_id,skipped) VALUES ($1,$2,true)`
	write(skip, owner, peer)
	write(skip, other, peer)
	first(peer)
	write(skip, owner, peer)
	first(liked)
	write(`DELETE FROM play_events WHERE user_id=$1`, owner)
	first(peer)

	// Pending analysis may retain a stale summary. Only the correction is current.
	write(`UPDATE track_analysis SET status='pending' WHERE track_id=$1`, anchor)
	seeds, _, err = library.RadioCandidates(ctx, owner, request)
	if err != nil || len(seeds) != 1 || seeds[0].Features.BPM != 120 || seeds[0].Features.Camelot != "" || seeds[0].Features.Mode != "major" {
		t.Fatalf("pending BPM correction or catalog mode lost: %+v, %v", seeds, err)
	}
	write(`UPDATE track_analysis SET overrides_json='{"camelot":{"value":"9A"}}' WHERE track_id=$1`, anchor)
	seeds, _, err = library.RadioCandidates(ctx, owner, request)
	if err != nil || len(seeds) != 1 || seeds[0].Features.BPM != 121 || seeds[0].Features.Camelot != "9A" || seeds[0].Features.Mode != "" {
		t.Fatalf("pending key correction or catalog tempo lost: %+v, %v", seeds, err)
	}
}
