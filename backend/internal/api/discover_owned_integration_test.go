package api

import (
	"context"
	"encoding/json"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/download"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
)

// A song added from a hand-picked upload is in the Library of the account that
// picked it, wherever Discover shows it, and nowhere else.
func TestDiscoverShowsAnAccountItsOwnPick(t *testing.T) {
	act := uuid.NewString()
	album := catalog.Record{Identity: catalog.Identity{Kind: catalog.Album, MBID: uuid.NewString(), Title: "Lantern", Artist: "Fixture Artist", ArtistMBIDs: []string{act}}, Weight: 5}
	song := catalogSong(act, "Copper Sky")
	song.Album, song.AlbumMBID, song.Weight = album.Title, album.MBID, 6
	edition := musicbrainz.DiscoverEdition{ReleaseMBID: uuid.NewString(), ReleaseGroupMBID: album.MBID, Title: album.Title, Artist: song.Artist,
		Status: "Official", Date: "2026-08-10", Formats: []string{"Digital Media"}, DiscCount: 1}
	f := newCatalogFixture(t, CatalogOptions{MetadataIndex: sourceIndex(t, album, song), Releases: &fakeReleases{
		editions: []musicbrainz.DiscoverEdition{edition}, tracklists: map[string]*musicbrainz.DiscoverEditionTracklist{
			edition.ReleaseMBID: {DiscoverEdition: edition, TrackCount: 1, Tracks: []musicbrainz.DiscoverEditionTrack{
				{DiscPosition: 1, TrackPosition: 1, Kind: "track", Title: song.Title, RecordingMBID: song.MBID}}},
		}}})

	// Both accounts have the same upload. Only one added it as this song.
	var track int64
	if err := f.db.QueryRow(`INSERT INTO tracks(identity_hash,title,storage_key,duration_ms) VALUES($1,'fan upload 0815','original',36000) RETURNING id`, uuid.NewString()).Scan(&track); err != nil {
		t.Fatal(err)
	}
	for _, user := range []uuid.UUID{f.account, f.other} {
		f.mustExec(`INSERT INTO user_library(user_id,track_id) VALUES($1,$2)`, user, track)
	}
	pick := download.Recording{MBID: song.MBID, Title: song.Title, Artist: song.Artist, Album: album.Title, ReleaseGroupMBID: album.MBID, Chosen: download.ChosenListener}
	if err := db.NewLibraryRepository(f.db).SaveRecording(context.Background(), f.account, "", track, pick); err != nil {
		t.Fatal(err)
	}

	shown := func(user uuid.UUID) [3]int64 {
		t.Helper()
		var page releasePage
		if w := f.send(user, "discover/releases/"+album.MBID, nil); w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &page) != nil || len(page.Tracks) != 1 {
			t.Fatalf("HTTP %d %s", w.Code, w.Body)
		}
		return [3]int64{f.music(user, "q=copper+sky&kind=song", 200).Results[0].TrackID,
			f.music(user, "kind=song&artistMbid="+act, 200).Results[0].TrackID, page.Tracks[0].TrackID}
	}
	if got := shown(f.account); got != [3]int64{track, track, track} {
		t.Errorf("the account that picked it sees %v; want %d everywhere", got, track)
	}
	if got := shown(f.other); got != [3]int64{} {
		t.Errorf("another account sees %v; want nothing", got)
	}
	f.mustExec(`DELETE FROM user_library WHERE user_id=$1`, f.account)
	if got := shown(f.account); got != [3]int64{} {
		t.Errorf("after removing the song: %v", got)
	}
}
