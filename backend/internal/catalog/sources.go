package catalog

import (
	"strconv"
	"strings"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/preview"
	"github.com/openmusicplayer/backend/internal/validators"
)

func sourceName(recording, name string) string {
	return uuid.NewSHA1(uuid.NameSpaceURL, []byte("soundq:catalog:"+recording+":"+name)).String()
}

func LibrarySource(recording string, track int64) Source {
	return Source{Provider: "library", Match: "owned", SourceID: sourceName(recording, "track:"+strconv.FormatInt(track, 10)), TrackID: track}
}

// External links are for manual inspection. Even an exact link is not permission
// to stream a full song, and URL identity never comes from an upload title.
func Link(recording, raw string, linked bool) (Source, bool) {
	provider := preview.CanonicalSourceType(raw)
	if provider != validators.SourceYouTube && (provider != validators.SourceSoundCloud || !strings.HasPrefix(raw, "https://soundcloud.com/")) {
		return Source{}, false
	}
	canonical := strings.Replace(raw, "https://music.youtube.com/", "https://www.youtube.com/", 1)
	match := "candidate"
	if linked {
		match = "linked"
	}
	return Source{SourceID: sourceName(recording, canonical), Provider: string(provider), URL: raw, Match: match}, true
}
