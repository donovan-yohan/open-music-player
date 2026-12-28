package catalog

import "testing"

func TestCatalogLinkIsAPublicPage(t *testing.T) {
	const recording = "82d99a23-c2c1-4a9f-87b7-1c4cf1bf9b74"
	a, ok := Link(recording, "https://music.youtube.com/watch?v=abcdefghijk", true)
	b, also := Link(recording, "https://www.youtube.com/watch?v=abcdefghijk", false)
	if !ok || !also || a.SourceID != b.SourceID || a.Match != "linked" || b.Match != "candidate" || a.CanSave || b.CanSave {
		t.Fatal(a, b)
	}
	for _, raw := range []string{"https://api.soundcloud.com/tracks/42", "https://soundcloud.com/artist/likes", "https://soundcloud.com/artist/sets", "https://soundcloud.com/DISCOVER/upload", "https://music.youtube.com/watch?v=abcdefghijk&list=wrong"} {
		if _, ok := Link(recording, raw, true); ok {
			t.Errorf("not a canonical song page: %s", raw)
		}
	}
}
