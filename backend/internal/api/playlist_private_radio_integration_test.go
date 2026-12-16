package api

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/db"
)

func TestPrivatePlaylistRadioAdd(t *testing.T) {
	database, _ := newPlaylistMixTestDB(t)
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	if err := database.CheckDatabaseNotProtected(ctx); err != nil {
		t.Fatal(err)
	}
	owner := seedMixUser(t, database, "playlist-radio@example.invalid")
	other := seedMixUser(t, database, "other-radio@example.invalid")
	tracks := db.NewTrackRepository(database)
	playlists := db.NewPlaylistRepository(database)
	shared := seedMixTrack(t, tracks, ctx, "Radio pick", 180000)
	var private int64
	if err := database.QueryRowContext(ctx, `INSERT INTO tracks(identity_hash,title,artist,private_owner_id,source_file_hash,file_size_bytes,storage_key,duration_ms)
		VALUES ($1,'Private','Artist',$2,'sha256:' || repeat('a',64),4096,'radio/private',120000) RETURNING id`, uuid.NewString(), owner).Scan(&private); err != nil {
		t.Fatal(err)
	}
	secret := uuid.NewString()
	service := auth.NewService(nil, nil, secret)
	router := NewRouterWithConfig(&RouterConfig{
		AuthService: service, AuthHandlers: auth.NewHandlers(service), PlaylistHandlers: NewPlaylistHandlers(playlists, tracks),
	})
	ownerToken := signNearbyTestToken(t, owner, secret)
	otherToken := signNearbyTestToken(t, other, secret)
	create := func(t *testing.T, user uuid.UUID) int64 {
		t.Helper()
		p := &db.Playlist{UserID: user, Name: "Radio"}
		if err := playlists.Create(ctx, p); err != nil {
			t.Fatal(err)
		}
		return p.ID
	}
	post := func(token string, id int64, route, body string) *httptest.ResponseRecorder {
		path := fmt.Sprintf("/api/v1/playlists/%d/%s", id, route)
		r := httptest.NewRequestWithContext(ctx, http.MethodPost, path, strings.NewReader(body))
		r.Header.Set("Content-Type", "application/json")
		if token != "" {
			r.Header.Set("Authorization", "Bearer "+token)
		}
		w := httptest.NewRecorder()
		router.ServeHTTP(w, r)
		return w
	}
	status := func(t *testing.T, w *httptest.ResponseRecorder, want int) {
		t.Helper()
		if w.Code != want {
			t.Fatalf("HTTP %d, want %d: %s", w.Code, want, w.Body)
		}
	}
	members := func(t *testing.T, id int64, want ...int64) {
		t.Helper()
		var got pq.Int64Array
		if err := database.QueryRowContext(ctx, `SELECT ARRAY(SELECT track_id FROM playlist_tracks WHERE playlist_id=$1 ORDER BY position)`, id).Scan(&got); err != nil || !slices.Equal(got, want) {
			t.Fatalf("playlist %d members %v, want %v: %v", id, got, want, err)
		}
	}
	batch := fmt.Sprintf(`{"trackIds":[%d,%d]}`, shared, shared)
	mixed := fmt.Sprintf(`{"trackIds":[%d,%d]}`, shared, private)
	ack := func(t *testing.T, id int64, route string, public bool) {
		t.Helper()
		w := post(ownerToken, id, route, batch)
		status(t, w, http.StatusOK)
		var got AddTracksResponse
		if err := json.Unmarshal(w.Body.Bytes(), &got); err != nil || !slices.Equal(got.Added, []int64{shared}) || !slices.Equal(got.Skipped, []int64{shared}) ||
			got.Playlist.ID != id || got.Playlist.IsPublic != public || got.Playlist.TrackCount != 1 || got.Playlist.DurationMs != 180000 {
			t.Fatalf("%s ACK: %s (%v)", route, w.Body, err)
		}
		members(t, id, shared)
	}

	t.Run("public_at_write", func(t *testing.T) {
		id := create(t, owner)
		// Readers still see private while the publication holds the row lock.
		tx, err := database.BeginTx(ctx, nil)
		if err != nil {
			t.Fatal(err)
		}
		defer tx.Rollback()
		var publisher int
		if err := tx.QueryRowContext(ctx, `UPDATE playlists SET is_public=true WHERE id=$1 RETURNING pg_backend_pid()`, id).Scan(&publisher); err != nil {
			t.Fatal(err)
		}
		done := make(chan *httptest.ResponseRecorder, 1)
		go func() { done <- post(ownerToken, id, "private-tracks", batch) }()
		for {
			var waiting bool
			if err := database.QueryRowContext(ctx, `SELECT EXISTS (
				SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
				AND query ILIKE '%FROM playlists%FOR UPDATE%' AND $1=ANY(pg_blocking_pids(pid)))`, publisher).Scan(&waiting); err != nil {
				t.Fatal(err)
			}
			if waiting {
				break
			}
			select {
			case w := <-done:
				t.Fatalf("Add returned before waiting for publication: %d %s", w.Code, w.Body)
			case <-ctx.Done():
				t.Fatal("Add never waited on the publishing transaction")
			case <-time.After(10 * time.Millisecond):
			}
		}
		if err := tx.Commit(); err != nil {
			t.Fatal(err)
		}
		select {
		case w := <-done:
			status(t, w, http.StatusForbidden)
		case <-ctx.Done():
			t.Fatal("Add did not finish after publication")
		}
		status(t, post(ownerToken, id, "private-tracks", batch), http.StatusForbidden)
		status(t, post(ownerToken, id, "tracks", mixed), http.StatusBadRequest)
		members(t, id)
		ack(t, id, "tracks", true)
	})

	t.Run("private_owner_and_track_admission", func(t *testing.T) {
		id := create(t, owner)
		peer := create(t, other)
		status(t, post("", id, "private-tracks", batch), http.StatusUnauthorized)
		status(t, post(otherToken, id, "private-tracks", batch), http.StatusForbidden)
		status(t, post(otherToken, peer, "private-tracks", mixed), http.StatusBadRequest)
		members(t, peer)
		members(t, id)
		ack(t, id, "private-tracks", false)
		status(t, post(ownerToken, id, "private-tracks", mixed), http.StatusOK)
		members(t, id, shared, private)
		ack(t, create(t, owner), "tracks", false)
	})
}
