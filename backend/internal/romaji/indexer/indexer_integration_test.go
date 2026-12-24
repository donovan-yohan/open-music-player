package indexer

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"slices"
	"strings"
	"sync"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/db"
)

// TestMain lets this test binary be the dictionary process, as the server is.
func TestMain(m *testing.M) {
	if len(os.Args) == 2 && os.Args[1] == ChildFlag {
		os.Exit(Child(os.Stdin, os.Stdout))
	}
	os.Exit(m.Run())
}

type fixture struct {
	*testing.T
	ctx       context.Context
	db        *db.DB
	tracks    *db.TrackRepository
	library   *db.LibraryRepository
	overrides *db.TrackMetadataOverrideRepository
	store     *db.RomajiRepository
	user      uuid.UUID
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	dsn := ""
	for _, name := range []string{"OMP_POSTGRES_TEST_DSN", "QA_DATABASE_URL", "DATABASE_URL"} {
		if dsn = os.Getenv(name); dsn != "" {
			break
		}
	}
	if dsn == "" {
		t.Skip("set OMP_POSTGRES_TEST_DSN, QA_DATABASE_URL, or DATABASE_URL to run romaji search integration tests")
	}
	if err := db.CheckDSNNotProtected(dsn); err != nil {
		t.Fatalf("refusing destructive test setup: %v", err)
	}
	raw, err := sql.Open("postgres", dsn)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = raw.Close() })
	database, ctx := &db.DB{DB: raw}, context.Background()
	if err := database.Migrate(); err != nil {
		t.Fatal(err)
	}
	if err := database.CheckDatabaseNotProtected(ctx); err != nil {
		t.Fatalf("refusing destructive test setup: %v", err)
	}
	if _, err := database.ExecContext(ctx, `TRUNCATE TABLE tracks, users RESTART IDENTITY CASCADE`); err != nil {
		t.Fatal(err)
	}
	f := &fixture{T: t, ctx: ctx, db: database,
		tracks: db.NewTrackRepository(database), library: db.NewLibraryRepository(database),
		overrides: db.NewTrackMetadataOverrideRepository(database), store: db.NewRomajiRepository(database)}
	f.user = f.addUser("owner")
	return f
}

func (f *fixture) must(err error) {
	f.Helper()
	if err != nil {
		f.Fatal(err)
	}
}

func (f *fixture) addUser(name string) uuid.UUID {
	f.Helper()
	id := uuid.New()
	_, err := f.db.ExecContext(f.ctx, `INSERT INTO users (id, email, username, password_hash) VALUES ($1, $2, $3, 'x')`, id, name+"@romaji.test", name)
	f.must(err)
	return id
}

func (f *fixture) add(title, artist, album string) int64 {
	f.Helper()
	var id int64
	f.must(f.db.QueryRowContext(f.ctx, `INSERT INTO tracks (identity_hash, title, artist, album) VALUES ($1, $2, NULLIF($3, ''), NULLIF($4, '')) RETURNING id`,
		uuid.NewString(), title, artist, album).Scan(&id))
	_, err := f.library.AddTrackToLibrary(f.ctx, f.user, id)
	f.must(err)
	return id
}

type memoryDictionary struct{ *reader }

func (d memoryDictionary) keys(names Names) (string, error) { return d.reader.keys(names), nil }
func (memoryDictionary) close() error                       { return nil }

var loadReader = sync.OnceValues(newReader)

func (f *fixture) index() int {
	f.Helper()
	count, err := update(f.ctx, f.store, func(context.Context) (dictionary, error) {
		read, err := loadReader()
		return memoryDictionary{read}, err
	})
	f.must(err)
	return count
}

// search returns the titles a user's library search finds, in order.
func (f *fixture) search(user uuid.UUID, query string) []string {
	f.Helper()
	found, total, err := f.library.GetUserLibrary(f.ctx, user, db.LibraryQueryOptions{Search: query, Limit: 100})
	f.must(err)
	if total != len(found) {
		f.Errorf("search %q: total %d for %d rows", query, total, len(found))
	}
	titles := []string{}
	for _, track := range found {
		titles = append(titles, track.Title)
	}
	return titles
}

var songs = [][3]string{
	{"夜に駆ける", "YOASOBI", "THE BOOK"},
	{"真夜中のドア〜Stay With Me", "松原みき", "POCKET PARK"},
	{"怪物", "YOASOBI", ""},
	{"心臓を捧げよ!", "Linked Horizon", "進撃の軌跡"},
	{"君はロックを聴かない", "あいみょん", "青春のエキサイトメント"},
	{"プラスティック・ラブ", "竹内まりや", "VARIETY"},
	{"丸ノ内サディスティック", "椎名林檎", "無罪モラトリアム"},
	{"少女A", "中森明菜", "バリエーション"},
	{"メルト", "初音ミク", ""},
	{"死ぬのがいいわ", "藤井 風", "HELP EVER HURT NEVER"},
	{"First Love", "宇多田ヒカル", "First Love"},
	{"ただ君に晴れ", "ヨルシカ", ""},
	{"RIDE ON TIME", "山下達郎", ""},
	{"Lemon", "米津玄師", ""},
	{"恋", "星野源", ""},
	{"うっせぇわ", "Ado", "狂言"},
	{"止めて", "東京事変", ""},
	{"おねがい", "大貫妙子", ""},
	{"竹田の子守唄", "赤い鳥", ""},
	{"One More Time", "Daft Punk", "Discovery"},
	{"Come To Me", "Björk", "Debut"},
}

func TestRomajiSearch(t *testing.T) {
	f := newFixture(t)
	for _, song := range songs {
		f.add(song[0], song[1], song[2])
	}
	if got := f.search(f.user, "yoru ni kakeru"); len(got) != 0 {
		t.Fatalf("found %v before indexing", got)
	}
	if count := f.index(); count != len(songs)-2 {
		t.Fatalf("indexed %d rows, want the %d with Japanese names", count, len(songs)-2)
	}

	for want, queries := range map[string][]string{
		"夜に駆ける":               {"yoru ni kakeru", "yorunikakeru", "Yoru ni kake", "kakeru", "yoasobi yoru ni kakeru", "yoru ni kakeru yoasobi"},
		"真夜中のドア〜Stay With Me": {"mayonaka no doa", "mayonaka no doa stay with me", "matsubara miki", "miki matsubara", "matubara", "miki", "matsubara miki mayonaka"},
		"怪物":                  {"kaibutsu", "kaibutu"},
		"心臓を捧げよ!":             {"shinzou wo sasageyo", "shinzo o sasageyo", "sinzou wo sasageyo", "shinzō o sasageyo", "sasageyo", "shingeki no kiseki"},
		"君はロックを聴かない":          {"kimi wa rokku wo kikanai", "kimi ha rokku o kikanai", "aimyon", "seishun no ekisaitomento"},
		"プラスティック・ラブ":          {"purasutikku rabu", "takeuchi mariya", "mariya takeuchi", "takeuti mariya"},
		"丸ノ内サディスティック":         {"marunouchi sadisutikku", "shiina ringo", "ringo shiina", "ringo marunouchi"},
		"少女A":                 {"nakamori akina", "akina nakamori", "shoujo a", "syouzyo a"},
		"メルト":                 {"hatsune miku", "miku hatsune", "meruto"},
		"死ぬのがいいわ":             {"shinu no ga ii wa", "sinu no ga iiwa", "fujii kaze", "kaze fujii", "huzii kaze", "kaze"},
		"First Love":          {"utada hikaru", "hikaru utada"},
		"ただ君に晴れ":              {"yorushika", "yorusika", "tada kimi ni hare"},
		"RIDE ON TIME":        {"yamashita tatsuro", "tatsurou yamashita", "yamashita tatsurō"},
		"Lemon":               {"yonezu kenshi", "kenshi yonezu", "yonezu lemon"},
		"恋":                   {"koi", "hoshino gen", "gen hoshino"},
		"うっせぇわ":               {"usseewa", "usseewa ado", "kyougen"},
		"止めて":                 {"tomete", "toukyou jihen", "tokyo jihen"},
	} {
		for _, query := range queries {
			if got := f.search(f.user, query); !slices.Equal(got, []string{want}) {
				t.Errorf("library %q = %v, want [%s]", query, got, want)
			}
			recordings, total, err := f.tracks.SearchRecordings(f.ctx, query, 20, 0)
			f.must(err)
			if total != 1 || recordings[0].Title != want {
				t.Errorf("recordings %q = %d rows, want only %s", query, total, want)
			}
		}
	}

	// English must not reach Japanese names that only sound alike.
	for query, want := range map[string][]string{
		"to me": {}, "one": {"One More Time"}, "take": {}, "tome": {}, "one more": {"One More Time"},
		"come to me": {"Come To Me"}, "me": {}, "no": {}, "kite": {}, "made": {},
	} {
		if got := f.search(f.user, query); !slices.Equal(got, want) {
			t.Errorf("library %q = %v, want %v", query, got, want)
		}
	}

	artists, total, err := f.tracks.SearchArtists(f.ctx, "miki matsubara", 20, 0)
	f.must(err)
	if total != 1 || artists[0].Name != "松原みき" {
		t.Errorf("artists = %v", artists)
	}
	// A title's reading must not return its artist, nor an artist's its album.
	if artists, _, err = f.tracks.SearchArtists(f.ctx, "mayonaka no doa", 20, 0); err != nil || len(artists) != 0 {
		t.Errorf("artists for a title = %v, %v", artists, err)
	}
	releases, total, err := f.tracks.SearchReleases(f.ctx, "shingeki no kiseki", 20, 0)
	f.must(err)
	if total != 1 || releases[0].Name != "進撃の軌跡" {
		t.Errorf("releases = %v", releases)
	}
}

func TestRomajiMatchesRankBelowTextMatches(t *testing.T) {
	f := newFixture(t)
	direct := f.add("Sakura", "Someone", "")
	japanese := f.add("桜", "だれか", "")
	f.index()
	for page, want := range []int64{direct, japanese} {
		found, total, err := f.library.GetUserLibrary(f.ctx, f.user, db.LibraryQueryOptions{Search: "sakura", Limit: 1, Offset: page})
		f.must(err)
		if total != 2 || len(found) != 1 || found[0].ID != want {
			t.Errorf("library page %d = %v of %d, want track %d of 2", page, found, total, want)
		}
		recordings, total, err := f.tracks.SearchRecordings(f.ctx, "sakura", 1, page)
		f.must(err)
		if total != 2 || len(recordings) != 1 || recordings[0].ID != want {
			t.Errorf("recordings page %d = %v of %d, want track %d of 2", page, recordings, total, want)
		}
	}
}

func TestRomajiFollowsRenamesAndEdits(t *testing.T) {
	f := newFixture(t)
	id := f.add("怪物", "YOASOBI", "")
	other := f.addUser("other")
	_, err := f.library.AddTrackToLibrary(f.ctx, other, id)
	f.must(err)
	var before, after string
	f.must(f.db.QueryRowContext(f.ctx, `SELECT xmin::text FROM tracks WHERE id = $1`, id).Scan(&before))
	f.index()
	f.must(f.db.QueryRowContext(f.ctx, `SELECT xmin::text FROM tracks WHERE id = $1`, id).Scan(&after))
	if before != after {
		t.Error("indexing rewrote the track row, which playback revisions depend on")
	}

	_, err = f.db.ExecContext(f.ctx, `UPDATE tracks SET title = '夜に駆ける' WHERE id = $1`, id)
	f.must(err)
	if got := f.search(f.user, "kaibutsu"); len(got) != 0 {
		t.Errorf("old name still matches before reindexing: %v", got)
	}
	f.index()
	if got := f.search(f.user, "yoru ni kakeru"); len(got) != 1 {
		t.Errorf("new name = %v", got)
	}
	if got := f.search(f.user, "kaibutsu"); len(got) != 0 {
		t.Errorf("old name = %v", got)
	}

	edit := func(title string) {
		t.Helper()
		_, err := f.overrides.Set(f.ctx, f.user, id, db.TrackMetadataOverrideInput{Title: &title})
		f.must(err)
		f.index()
	}
	edit("群青")
	for query, want := range map[string]int{"gunjou": 1, "yoasobi gunjou": 1, "yoru ni kakeru": 1} {
		if got := f.search(f.user, query); len(got) != want {
			t.Errorf("edited %q = %v", query, got)
		}
	}
	if got := f.search(other, "gunjou"); len(got) != 0 {
		t.Errorf("another user's edit matched: %v", got)
	}
	edit("三原色")
	if got := f.search(f.user, "gunjou"); len(got) != 0 {
		t.Errorf("old edit = %v", got)
	}
	if got := f.search(f.user, "sangenshoku"); len(got) != 1 {
		t.Errorf("new edit = %v", got)
	}
	f.must(f.overrides.Delete(f.ctx, f.user, id))
	if got := f.search(f.user, "sangenshoku"); len(got) != 0 {
		t.Errorf("removed edit = %v", got)
	}

	_, err = f.db.ExecContext(f.ctx, `UPDATE tracks SET title = 'Monster' WHERE id = $1`, id)
	f.must(err)
	f.index()
	var keys string
	f.must(f.db.QueryRowContext(f.ctx, `SELECT keys::text FROM track_romaji WHERE track_id = $1`, id).Scan(&keys))
	if keys != "" {
		t.Errorf("keys for a name without Japanese = %q", keys)
	}
}

func TestRomajiRestartIsIdempotent(t *testing.T) {
	f := newFixture(t)
	f.add("夜に駆ける", "YOASOBI", "")
	f.add("Plain", "Name", "")
	// This test runs the dictionary in its child process, as the server does.
	count, err := Update(f.ctx, f.store)
	if err != nil || count != 1 {
		t.Fatalf("first pass wrote %d rows, %v; want 1", count, err)
	}
	f.must(f.db.Migrate())
	if count, err = Update(f.ctx, f.store); err != nil || count != 0 {
		t.Errorf("second pass wrote %d rows, %v; want 0", count, err)
	}
	pending, err := f.store.Pending(f.ctx, Version+1, 10)
	f.must(err)
	if len(pending) != 1 {
		t.Errorf("a new version left %d rows pending, want 1", len(pending))
	}
	if got := f.search(f.user, "yoru ni kakeru"); len(got) != 1 {
		t.Errorf("after restart = %v", got)
	}
}

func TestRomajiKeepsPrivateTracksHidden(t *testing.T) {
	f := newFixture(t)
	other := f.addUser("other")
	var id int64
	f.must(f.db.QueryRowContext(f.ctx, `INSERT INTO tracks (identity_hash, title, artist, private_owner_id, source_file_hash, file_size_bytes, storage_key)
		VALUES ('private', '秘密の歌', '松原みき', $1, $2, 1, 'private.mp3') RETURNING id`, f.user, "sha256:"+strings.Repeat("a", 64)).Scan(&id))
	_, err := f.library.AddTrackToLibrary(f.ctx, f.user, id)
	f.must(err)
	f.index()
	for _, query := range []string{"himitsu no uta", "matsubara miki"} {
		if got := f.search(f.user, query); len(got) != 1 {
			t.Errorf("owner %q = %v", query, got)
		}
		if got := f.search(other, query); len(got) != 0 {
			t.Errorf("other user %q = %v", query, got)
		}
		if _, total, err := f.tracks.SearchRecordings(f.ctx, query, 20, 0); err != nil || total != 0 {
			t.Errorf("shared recordings %q = %d, %v", query, total, err)
		}
		if _, total, err := f.tracks.SearchArtists(f.ctx, query, 20, 0); err != nil || total != 0 {
			t.Errorf("shared artists %q = %d, %v", query, total, err)
		}
	}
}

func TestUpdateCoversSeveralBatches(t *testing.T) {
	f := newFixture(t)
	_, err := f.db.ExecContext(f.ctx, `INSERT INTO tracks (identity_hash, title) SELECT 'batch' || g, '夜 ' || g FROM generate_series(1, $1) g`, batchSize*2)
	f.must(err)
	if count := f.index(); count != batchSize*2 {
		t.Errorf("indexed %d rows, want %d", count, batchSize*2)
	}
	if _, total, err := f.tracks.SearchRecordings(f.ctx, fmt.Sprintf("yoru %d", batchSize), 20, 0); err != nil || total == 0 {
		t.Errorf("last batch total = %d, %v", total, err)
	}
}
