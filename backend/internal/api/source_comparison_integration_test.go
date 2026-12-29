package api

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
)

func TestSourceComparisonKeepsOneSongAndDistinctLibraryCopies(t *testing.T) {
	f := newCatalogFixture(t, CatalogOptions{})
	song := catalogSong(uuid.NewString(), "Copper Sky")
	live := catalogSong(song.ArtistMBIDs[0], song.Title)
	live.Version = "live"
	f.importRows(0, 1, song, live)
	first, second := f.owned(song), f.owned(song)
	f.owned(live)
	f.playlist(first, second)
	f.mustExec(`UPDATE tracks SET codec='mp3',bitrate_kbps=320,file_size_bytes=1440000,sample_rate_hz=44100,source_type='youtube' WHERE id=$1`, first)
	f.mustExec(`UPDATE tracks SET codec='flac',file_size_bytes=4000000,source_type='untrusted/private' WHERE id=$1`, second)
	f.mustExec(`INSERT INTO user_library(user_id,track_id) VALUES($1,$2)`, f.other, second)
	type source struct {
		SourceID string
		TrackID  int64
		Audio    struct {
			Format, Origin                                   string
			SizeBytes, BitrateKbps, SampleRateHz, DurationMS int
		}
	}
	path := "recordings/" + song.MBID + "/sources"
	for _, user := range []uuid.UUID{f.account, f.other} {
		var got struct {
			Recording catalog.Entry
			Sources   []source
		}
		response := f.request(user, path, nil, 200, &got)
		if got.Recording.MBID != song.MBID || bytes.Contains(response.Body.Bytes(), []byte("untrusted")) || strings.Contains(response.Body.String(), "original") {
			t.Fatalf("changed identity or leaked storage metadata: %+v", got)
		}
		if user == f.other {
			if len(got.Sources) != 1 || got.Sources[0].TrackID != second || got.Sources[0].SourceID != catalog.LibrarySource(song.MBID, second).SourceID {
				t.Fatalf("wrong listener: %+v", got)
			}
			continue
		}
		if len(got.Sources) != 2 || got.Sources[0].TrackID != first || got.Sources[1].TrackID != second || got.Sources[0].SourceID == got.Sources[1].SourceID {
			t.Fatalf("lost or substituted a copy: %+v", got)
		}
		a, b := got.Sources[0].Audio, got.Sources[1].Audio
		if a.Format != "mp3" || a.Origin != "youtube" || a.SizeBytes != 1440000 || a.BitrateKbps != 320 || a.SampleRateHz != 44100 || a.DurationMS != 36000 ||
			b.Format != "flac" || b.Origin != "" || b.SizeBytes != 4000000 || b.BitrateKbps != 0 {
			t.Fatalf("audio facts must belong to each copy, got %+v and %+v", a, b)
		}
	}
	f.count("playlist_tracks", 2)
	f.count("user_library", 4)
	f.count("download_jobs", 0)
	var page catalog.Page
	f.request(f.account, "search?q=Copper+Sky&kind=song", nil, 200, &page)
	if len(page.Results) != 2 || page.Results[0].MBID == page.Results[1].MBID {
		data, _ := json.Marshal(page)
		t.Fatalf("recording search should return one hit per take: %s", data)
	}
}
