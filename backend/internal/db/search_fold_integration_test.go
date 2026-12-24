package db

import (
	"context"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/textfold"
)

func TestSearchFoldAgreesWithGo(t *testing.T) {
	database, ctx := newSearchTestDB(t)
	for _, value := range []string{
		"", "Plain ASCII 123", "Beyoncé", "Beyonce\u0301", "ROSALÍA", "Señorita", "Tití Me Preguntó",
		"Ça plane pour moi", "Sigur Rós", "MØ", "Łona", "Đorđe Balašević", "Björk Guðmundsdóttir", "Þursaflokkurinn",
		"Işın Karaca", "İstanbul", "Straße", "STRAẞE", "Æon Flux", "Cœur de pirate", "Ａ＆Ｂ ＴＡＮＵＫＩ", "ﬁre", "𝙏𝘼𝙉𝙐𝙆𝙄", "№ 5 ½", "Ⅷ",
		"夜に駆ける", "ガラス", "ｶﾞﾗｽ", "か\u3099", "は は\u309a ば", "뉴진스", "Кино й", "Ελλάδα", "tiếng Việt", "¿Qué? “x” … ~",
	} {
		var got string
		if err := database.QueryRowContext(ctx, `SELECT omp_search_fold($1)`, value).Scan(&got); err != nil {
			t.Fatalf("omp_search_fold(%q): %v", value, err)
		}
		if want := textfold.Fold(value); got != want {
			t.Errorf("omp_search_fold(%q) = %q, textfold.Fold = %q", value, got, want)
		}
	}
}

func searchLibraryIDs(t *testing.T, repo *LibraryRepository, ctx context.Context, user uuid.UUID, search string) []int64 {
	t.Helper()
	tracks, total, err := repo.GetUserLibrary(ctx, user, LibraryQueryOptions{Search: search, Limit: 100})
	if err != nil {
		t.Fatalf("library search %q: %v", search, err)
	}
	if total != len(tracks) {
		t.Fatalf("library search %q: total %d for %d rows", search, total, len(tracks))
	}
	return idOrder(tracks)
}

func TestSearchIgnoresAccentsAgainstPostgres(t *testing.T) {
	database, ctx := newLibraryQueryTestDB(t)
	tracks, library := NewTrackRepository(database), NewLibraryRepository(database)
	overrides, playlists := NewTrackMetadataOverrideRepository(database), NewPlaylistRepository(database)
	user := seedQueryUser(t, database, "accents@test.local")
	other := seedQueryUser(t, database, "accents-other@test.local")

	accented := seedQueryTrack(t, tracks, ctx, "Beyoncé", "Señorita", "Déjà Vu", 1000)
	plain := seedQueryTrack(t, tracks, ctx, "Rosalia", "Malamente", "Cancion", 2000)
	edited := seedQueryTrack(t, tracks, ctx, "Uploader", "raw upload", "", 3000)
	for _, id := range []int64{accented, plain, edited} {
		for _, owner := range []uuid.UUID{user, other} {
			if _, err := library.AddTrackToLibrary(ctx, owner, id); err != nil {
				t.Fatal(err)
			}
		}
	}
	title, artist, album := "Tití Me Preguntó", "Sigur Rós", "Ágætis byrjun"
	if _, err := overrides.Set(ctx, user, edited, TrackMetadataOverrideInput{Title: &title, Artist: &artist, Album: &album}); err != nil {
		t.Fatal(err)
	}

	for search, want := range map[string]int64{
		"beyonce": accented, "Beyoncé": accented, "beyonce\u0301": accented, "senorita": accented, "señor": accented,
		"deja vu": accented, "déjà": accented, "beyonce senorita": accented,
		"rosalía": plain, "rosalia": plain, "canción": plain,
		"titi me pregunto": edited, "tití": edited, "sigur ros": edited, "agaetis": edited, "ágætis": edited, "sigur upload": edited,
	} {
		if got := searchLibraryIDs(t, library, ctx, user, search); len(got) != 1 || got[0] != want {
			t.Errorf("library search %q = %v, want [%d]", search, got, want)
		}
	}
	if got := searchLibraryIDs(t, library, ctx, other, "sigur ros"); len(got) != 0 {
		t.Errorf("another user's edit matched: %v", got)
	}

	for _, search := range []string{"beyonce", "beyoncé"} {
		if got, total, err := tracks.SearchRecordings(ctx, search, 20, 0); err != nil || total != 1 || got[0].ID != accented {
			t.Errorf("SearchRecordings(%q) = %v, %d, %v", search, got, total, err)
		}
		if got, total, err := tracks.SearchArtists(ctx, search, 20, 0); err != nil || total != 1 || got[0].Name != "Beyoncé" {
			t.Errorf("SearchArtists(%q) = %v, %d, %v", search, got, total, err)
		}
	}
	if got, total, err := tracks.SearchReleases(ctx, "deja vu", 20, 0); err != nil || total != 1 || got[0].Name != "Déjà Vu" {
		t.Errorf("SearchReleases = %v, %d, %v", got, total, err)
	}
	if database.TrigramEnabled {
		if got, _, err := tracks.SearchRecordings(ctx, "beyomce", 20, 0); err != nil || len(got) != 1 || got[0].ID != accented {
			t.Errorf("typo without the accent = %v, %v", got, err)
		}
	}

	if err := playlists.Create(ctx, &Playlist{UserID: user, Name: "Canções"}); err != nil {
		t.Fatal(err)
	}
	for _, search := range []string{"cancoes", "Canções", "NÇÕ"} {
		if _, total, err := playlists.GetByUserID(ctx, user, ListPlaylistsParams{Query: search, Limit: 20}); err != nil || total != 1 {
			t.Errorf("playlist search %q total = %d, %v", search, total, err)
		}
	}
}
