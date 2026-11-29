package api

import (
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestPlayAlongRoutesRequireAuthenticationEvenWhenDisabled(t *testing.T) {
	router := NewRouterWithConfig(&RouterConfig{})
	for _, test := range []struct{ method, path string }{
		{http.MethodGet, "/api/v1/tracks/7/play-along"},
		{http.MethodPost, "/api/v1/tracks/7/play-along/chords"},
	} {
		t.Run(test.method, func(t *testing.T) {
			response := httptest.NewRecorder()
			router.ServeHTTP(response, httptest.NewRequest(test.method, test.path, nil))
			if response.Code != http.StatusUnauthorized {
				t.Fatalf("got %d, want 401 at %s", response.Code, test.path)
			}
		})
	}
}
