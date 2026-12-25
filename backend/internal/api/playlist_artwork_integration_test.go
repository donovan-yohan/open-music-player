package api

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strconv"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/db"
)

func TestPlaylistDetailIncludesTrackArtwork(t *testing.T) {
	database, ctx := newPlaylistMixTestDB(t)
	playlists := db.NewPlaylistRepository(database)
	h := NewPlaylistHandlers(playlists, db.NewTrackRepository(database))
	authService := auth.NewService(db.NewUserRepository(database), db.NewTokenRepository(database), uuid.NewString())
	registered, err := authService.Register(ctx, "artwork-owner@example.test", uuid.NewString(), "owner")
	if err != nil {
		t.Fatalf("register owner: %v", err)
	}
	claims, err := authService.ValidateAccessToken(registered.AccessToken)
	if err != nil {
		t.Fatalf("read owner: %v", err)
	}
	ownerID, err := uuid.Parse(claims.UserID)
	if err != nil {
		t.Fatalf("parse owner: %v", err)
	}

	want := []string{"https://covers.example.test/stored.jpg", "https://thumbs.example.test/provider.jpg", "", ""}
	ids := make([]int64, 0, len(want))
	for i, row := range []struct{ cover, metadata any }{
		{want[0], nil},
		{nil, `{"raw_provider":{"thumbnail":"` + want[1] + `"}}`},
		{nil, nil},
		{"http://user:secret@covers.example.test/unsafe.jpg", nil},
	} {
		var id int64
		if err := database.QueryRowContext(ctx, `INSERT INTO tracks (identity_hash, title, cover_art_url, metadata_json)
			VALUES ($1, $2, $3, $4) RETURNING id`, uuid.NewString(), "Track "+strconv.Itoa(i), row.cover, row.metadata).Scan(&id); err != nil {
			t.Fatalf("insert track %d: %v", i, err)
		}
		ids = append(ids, id)
	}
	playlist := &db.Playlist{UserID: ownerID, Name: "Covers"}
	if err := playlists.Create(ctx, playlist); err != nil {
		t.Fatalf("create playlist: %v", err)
	}
	if _, err := playlists.AddTracks(ctx, playlist.ID, ids); err != nil {
		t.Fatalf("add tracks: %v", err)
	}

	id := strconv.FormatInt(playlist.ID, 10)
	req := httptest.NewRequest(http.MethodGet, "/api/v1/playlists/"+id, nil)
	req.SetPathValue("id", id)
	req = req.WithContext(context.WithValue(req.Context(), auth.UserContextKey, &auth.UserContext{UserID: ownerID}))
	rec := httptest.NewRecorder()
	h.GetPlaylist(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET playlist status = %d; body = %s", rec.Code, rec.Body.String())
	}
	var got struct {
		Tracks []map[string]any `json:"tracks"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &got); err != nil {
		t.Fatalf("decode playlist: %v", err)
	}
	if len(got.Tracks) != len(want) {
		t.Fatalf("tracks = %d, want %d", len(got.Tracks), len(want))
	}
	for i, track := range got.Tracks {
		artwork, present := track["artworkUrl"]
		if present != (want[i] != "") || present && artwork != want[i] {
			t.Errorf("track %d artworkUrl = %v (present %t), want %q", i, artwork, present, want[i])
		}
	}
}
