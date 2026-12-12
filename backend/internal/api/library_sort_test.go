package api

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"slices"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/auth"
)

// authedLibraryRequest builds a GET /api/v1/library request carrying a valid
// user context so the handler proceeds past the auth check to sort validation.
func authedLibraryRequest(rawQuery string) *http.Request {
	req := httptest.NewRequest(http.MethodGet, "/api/v1/library?"+rawQuery, nil)
	ctx := context.WithValue(req.Context(), auth.UserContextKey, &auth.UserContext{
		UserID: uuid.New(),
		Email:  "sort@test.local",
	})
	return req.WithContext(ctx)
}

// TestGetLibraryRejectsUnknownSort confirms an unrecognized sort value is a 400
// with INVALID_SORT before any repository access (nil repo is never touched).
func TestGetLibraryRejectsUnknownSort(t *testing.T) {
	h := NewLibraryHandlers(nil, nil)

	rec := httptest.NewRecorder()
	h.GetLibrary(rec, authedLibraryRequest("sort=bogus"))

	if rec.Code != http.StatusBadRequest {
		t.Fatalf("status = %d; want %d", rec.Code, http.StatusBadRequest)
	}
	var body LibraryErrorResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
		t.Fatalf("decode error body: %v", err)
	}
	if body.Code != "INVALID_SORT" {
		t.Fatalf("code = %q; want INVALID_SORT", body.Code)
	}
}

// TestGetLibraryAcceptsDurationSort confirms sort=duration passes validation. A
// valid sort proceeds to the repository call; with a nil repo that panics, so a
// recovered panic proves validation accepted the value (no 400 was written).
func TestGetLibraryAcceptsDurationSort(t *testing.T) {
	h := NewLibraryHandlers(nil, nil)
	rec := httptest.NewRecorder()

	defer func() {
		_ = recover() // expected: nil libraryRepo dereference after validation passes
		if rec.Code == http.StatusBadRequest {
			t.Fatalf("sort=duration was rejected with 400; want accepted")
		}
	}()

	h.GetLibrary(rec, authedLibraryRequest("sort=duration&order=asc"))
	t.Fatalf("expected nil-repo panic after validation, but handler returned cleanly")
}

func TestGetLibraryStablePages(t *testing.T) {
	f := newMembershipFixture(t)
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	if err := f.database.CheckDatabaseNotProtected(ctx); err != nil {
		t.Fatal(err)
	}

	// Tie every sort key across two page boundaries. The fixture's smaller ID
	// is older and doesn't match the search, so ID alone isn't a valid order.
	var tied []int64
	err := f.database.QueryRowContext(ctx, `WITH seeded AS (
		INSERT INTO tracks (identity_hash, title, artist, duration_ms)
		SELECT 'paging-' || n, 'Paging', 'Artist', 60000 FROM generate_series(1, 42) n
		RETURNING id
	) SELECT array_agg(id ORDER BY id) FROM seeded`).Scan(pq.Array(&tied))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := f.database.ExecContext(ctx, `INSERT INTO user_library (user_id, track_id, added_at)
		SELECT $1, id, '2025-01-02'::timestamptz FROM unnest($2::bigint[]) id ORDER BY id DESC`, f.user, pq.Array(tied)); err != nil {
		t.Fatal(err)
	}
	if _, err := f.database.ExecContext(ctx, `INSERT INTO user_library (user_id, track_id, added_at)
		VALUES ($1, $2, '2025-01-01')`, f.user, f.track); err != nil {
		t.Fatal(err)
	}

	token := f.token(f.user)
	last := slices.Concat(tied, []int64{f.track})
	first := slices.Concat([]int64{f.track}, tied)
	for _, tc := range []struct {
		name, query string
		want        []int64
	}{
		{"default", "", last},
		{"search", "&q=paging", tied},
		{"added_at", "&sort=added_at&order=asc", first},
		{"title", "&sort=title&order=asc", first},
		{"artist", "&sort=artist&order=desc", last},
		{"duration", "&sort=duration&order=desc", last},
	} {
		t.Run(tc.name, func(t *testing.T) {
			const limit = 20
			for pass := range 2 {
				var ids []int64
				for offset := 0; offset < len(tc.want); offset += limit {
					path := fmt.Sprintf("/api/v1/library?limit=%d&offset=%d%s", limit, offset, tc.query)
					r := httptest.NewRequestWithContext(ctx, http.MethodGet, path, nil)
					r.Header.Set("Authorization", "Bearer "+token)
					w := httptest.NewRecorder()
					f.router.ServeHTTP(w, r)
					var page struct {
						Tracks               []struct{ ID int64 }
						Total, Limit, Offset int
					}
					if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &page) != nil {
						t.Fatalf("%s: HTTP %d: %s", path, w.Code, w.Body)
					}
					if page.Total != len(tc.want) || page.Limit != limit || page.Offset != offset || len(page.Tracks) != min(limit, len(tc.want)-offset) {
						t.Fatalf("%s: unexpected page %+v", path, page)
					}
					for _, track := range page.Tracks {
						ids = append(ids, track.ID)
					}
				}
				if !slices.Equal(ids, tc.want) {
					t.Fatalf("pass %d: paged IDs %v, want %v", pass, ids, tc.want)
				}
			}
		})
	}
}
