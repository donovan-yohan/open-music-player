package api

import (
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/openmusicplayer/backend/internal/auth"
)

func TestCatalogEndpointsRequireAccount(t *testing.T) {
	service := auth.NewService(nil, nil, "test-only")
	router := NewRouterWithConfig(&RouterConfig{AuthHandlers: auth.NewHandlers(service), AuthService: service})
	const song = "/catalog/recordings/9fd64b44-f957-4ccf-ab8e-e70d2d40dc65"
	for _, tc := range []struct{ method, path string }{
		{"GET", "/catalog/search?q=artist"}, {"GET", "/catalog/releases"},
		{"GET", song + "/sources"}, {"GET", song + "/stream"}, {"POST", song + "/save"}, {"POST", song + "/reject"}, {"POST", song + "/restore"},
		{"GET", "/catalog/release-groups/9fd64b44-f957-4ccf-ab8e-e70d2d40dc65/offers"}, {"POST", "/catalog/recommendations"},
	} {
		req := httptest.NewRequest(tc.method, "/api/v1"+tc.path, nil)
		w := httptest.NewRecorder()
		router.ServeHTTP(w, req)
		if w.Code != http.StatusUnauthorized {
			t.Errorf("%s %s status %d, want 401", tc.method, tc.path, w.Code)
		}
	}
}
