package db

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"unicode"

	"github.com/google/uuid"
	"github.com/lib/pq"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/radio"
	"github.com/openmusicplayer/backend/internal/taste"
)

func (r LibraryRepository) WithRadioArtistAlgorithm(algorithm string) *LibraryRepository {
	r.radioArtistAlgorithm = algorithm
	return &r
}

// One read snapshot per page. Imported preferences are evidence, never rows
// in either source window, and no transaction is held across storage probes.
type radioWindow struct {
	request            radio.Request
	seedIDs            []int64
	excluded, blocked  []string
	profile            taste.Index
	groups             []radio.PlaylistGroup
	published          bool
	discover           bool
	selected, personal []catalog.Seed
}

func (r *LibraryRepository) RadioCandidates(ctx context.Context, user uuid.UUID, req radio.Request) ([]radio.Seed, []radio.Candidate, error) {
	if user == uuid.Nil || req.Limit() == 0 {
		return nil, nil, radio.ErrInvalidRequest
	}
	ctx, cancel := context.WithTimeout(ctx, radioReadTimeout)
	defer cancel()
	tx, err := r.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true, Isolation: sql.LevelRepeatableRead})
	if err != nil {
		return nil, nil, fmt.Errorf("begin radio snapshot: %w", err)
	}
	defer tx.Rollback()
	w := radioWindow{request: req, seedIDs: req.Seeds(), excluded: []string{}, blocked: []string{}}
	if r.radioPool != nil && req.Context().Kind != "" && req.Context().Sources != "library" {
		if err := tx.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM radio_origins WHERE enabled AND expires_at>now())`).Scan(&w.discover); err != nil {
			return nil, nil, err
		}
	}
	if err := w.load(ctx, tx, user, r.radioArtistAlgorithm); err != nil {
		if errors.Is(err, catalog.ErrNotFound) {
			return nil, nil, nil
		}
		return nil, nil, fmt.Errorf("read radio context: %w", err)
	}
	seeds, candidates, err := r.ownedRadio(ctx, tx, user, w)
	if err != nil {
		return nil, nil, err
	}
	source := req.Context()
	if source.Kind != "" && len(seeds) != len(w.seedIDs) {
		// A missing or foreign seed must not silently become personal shuffle.
		return nil, nil, nil
	}
	if source.SeedMBID != "" {
		s := w.selected[0]
		f := radio.Features{BPM: s.BPM, Camelot: s.Camelot}
		r.applyRecording(&f, s.Record)
		seeds = []radio.Seed{{Features: f}}
	}
	if w.published && source.Sources != "library" {
		streams, err := r.radioRecordings(ctx, tx, user, w, seeds)
		if err != nil {
			return nil, nil, fmt.Errorf("read radio recordings: %w", err)
		}
		candidates = append(candidates, streams...)
	}
	if w.discover {
		more, err := r.proposals(ctx, tx, user, w, seeds, candidates)
		if err != nil {
			return nil, nil, fmt.Errorf("read radio discovery: %w", err)
		}
		candidates = append(candidates, more...)
	}
	if err := tx.Commit(); err != nil {
		return nil, nil, fmt.Errorf("commit radio snapshot: %w", err)
	}
	return seeds, candidates, nil
}

// Removing a song from the Library can leave its playlist position intact.
// Count and sample the same accessible members used for artist/genre evidence.
const radioPlaylistMembers = `
	FROM playlist_tracks p JOIN user_library l ON l.track_id=p.track_id AND l.user_id=$1
	JOIN tracks t ON t.id=l.track_id AND (t.private_owner_id IS NULL OR t.private_owner_id=$1)
	WHERE p.playlist_id=$2`

func (w *radioWindow) load(ctx context.Context, tx *sql.Tx, user uuid.UUID, algorithm string) error {
	if w.request.Mode() == "" {
		return nil
	}
	c := w.request.Context()
	if c.Kind == "playlist" {
		// Include both ends and evenly spaced positions, anchored on the tail.
		// A private empty playlist is distinct from a missing/inaccessible one.
		err := tx.QueryRowContext(ctx, `SELECT ARRAY(
          SELECT track_id FROM (
            SELECT p.track_id,row_number() OVER(ORDER BY p.position DESC,p.track_id) n, count(*) OVER() total
            `+radioPlaylistMembers+`
          ) ordered WHERE total<=$3 OR n IN (SELECT 1+((total-1)*k)/($3-1) FROM generate_series(0,$3-1)k)
          ORDER BY n
        ) FROM playlists WHERE id=$2 AND user_id=$1 AND NOT is_public`, user, c.PlaylistID, radio.MaxSeeds).Scan(pq.Array(&w.seedIDs))
		if errors.Is(err, sql.ErrNoRows) {
			return catalog.ErrNotFound
		}
		if err != nil {
			return fmt.Errorf("read playlist seeds: %w", err)
		}
		w.groups, err = playlistGroups(ctx, tx, user, c.PlaylistID)
		if err != nil {
			return err
		}
	}
	profile, err := readListeningTaste(ctx, tx, user)
	if err != nil {
		return err
	}
	if c.Kind == "" {
		w.profile = profile.ActiveIndex()
		return nil
	}
	w.profile = profile.Index()
	w.excluded, w.blocked, err = recommendationFilters(ctx, tx, user)
	if err != nil {
		return err
	}
	w.excluded = append(w.excluded, c.ExcludeMBIDs...)
	if _, err = readPublication(ctx, tx); errors.Is(err, catalog.ErrUnpublished) {
		if w.discover {
			return w.offeredSeed(ctx, tx, user)
		}
		if c.Sources == "catalog" {
			return catalog.ErrUnpublished
		}
		if c.SeedMBID != "" {
			return catalog.ErrNotFound
		}
		return nil
	} else if err != nil {
		return err
	}
	w.published = true
	if len(w.seedIDs) > 0 || c.SeedMBID != "" {
		w.selected, err = selectedCatalogSeeds(ctx, tx, user, catalog.Recommendation{SeedTrackIDs: w.seedIDs, SeedMBID: c.SeedMBID})
		if err != nil {
			return err
		}
		if c.SeedMBID != "" && len(w.selected) != 1 {
			if w.discover {
				return w.offeredSeed(ctx, tx, user)
			}
			return catalog.ErrNotFound
		}
	}
	if len(w.profile.Artists) > 0 {
		w.personal, err = tasteSeeds(ctx, tx, w.profile, w.excluded, w.blocked)
		if err != nil {
			return err
		}
	}
	// Expand once against local, published evidence. Personal neighbors must
	// not count as playlist matches just because the listener likes them.
	all := append(w.selected, w.personal...)
	if len(all) > 0 {
		if err = expandCatalogSeeds(ctx, tx, all, algorithm); err != nil {
			return err
		}
		w.selected, w.personal = all[:len(w.selected)], all[len(w.selected):]
	}
	for _, s := range w.selected {
		w.excluded = append(w.excluded, s.MBID)
	}
	return nil
}

// Aggregate the whole private list before bounding the evidence passed to
// the scorer. The owned-track check applies to every member, not only seeds.
func playlistGroups(ctx context.Context, tx *sql.Tx, user uuid.UUID, id int64) ([]radio.PlaylistGroup, error) {
	rows, err := tx.QueryContext(ctx, `
		SELECT COALESCE(t.artist,''), CASE WHEN t.mb_verified THEN t.mb_artist_id END,
		       COALESCE(t.genre,''), count(*)
		`+radioPlaylistMembers+`
		GROUP BY 1,2,3 ORDER BY count(*) DESC,1,2,3 LIMIT $3`, user, id, radio.CandidateLimit)
	if err != nil {
		return nil, fmt.Errorf("read playlist groups: %w", err)
	}
	defer rows.Close()
	var groups []radio.PlaylistGroup
	for rows.Next() {
		var group radio.PlaylistGroup
		var artist uuid.NullUUID
		if err := rows.Scan(&group.Features.Artist, &artist, &group.Features.Genre, &group.Songs); err != nil {
			return nil, fmt.Errorf("scan playlist groups: %w", err)
		}
		group.Features.VerifiedArtistID = artist.UUID
		groups = append(groups, group)
	}
	return groups, rows.Err()
}

func (r *LibraryRepository) applyRecording(f *radio.Features, rec catalog.Record) {
	f.Artist = rec.Artist
	if len(rec.ArtistMBIDs) > 0 {
		f.VerifiedArtistID, _ = uuid.Parse(rec.ArtistMBIDs[0])
	}
	if r.radioCatalog != nil {
		if p, ok := r.radioCatalog.Lookup(rec.MBID, rec.Title, rec.Artist, rec.DurationMS); ok {
			applyRadioProfile(f, p)
		}
	}
}

// radioTasteKey mirrors taste.Key before the candidate limits. SQL fragments
// are fixed column expressions and bind positions, never listener input.
// Use the Unicode White_Space set rather than locale-dependent [[:space:]].
func radioTasteKey(column, caseArgs string) string {
	const spaces = `'[\u0009-\u000D\u0020\u0085\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000]+'`
	return `translate(normalize(trim(regexp_replace((` + column + `) COLLATE "C", ` + spaces + `, ' ', 'g')), NFC), ` + caseArgs + `)`
}

// PostgreSQL lower() can be ASCII-only or locale-specific. Bind Go's simple
// lowercase mapping once per query. Keep printable ASCII at the front so
// translate doesn't scan the whole mapping for common unchanged characters.
var radioCaseFrom, radioCaseTo = func() (string, string) {
	var from strings.Builder
	for r := ' '; r <= '~'; r++ {
		from.WriteRune(r)
	}
	for _, span := range unicode.CaseRanges {
		for r := rune(span.Lo); r <= rune(span.Hi); r++ {
			if r > unicode.MaxASCII && unicode.ToLower(r) != r {
				from.WriteRune(r)
			}
		}
	}
	return from.String(), strings.ToLower(from.String())
}()

// Retrieval hints for the bounded SQL windows, not scores. A matching label
// cannot overrule different verified artists in the final ranking.
type radioHints struct {
	credits, genres, artistIDs []string
	unverified                 []string
	direct, albums, neighbors  []string
	library, imports           []string
	libraryIDs, importIDs      []string
	loneArtists, loneTitles    []string
}

func (w *radioWindow) hints() radioHints {
	var h radioHints
	if w.request.Context().Kind == "" {
		return h
	}
	for _, group := range w.groups {
		f := group.Features
		h.genres = append(h.genres, taste.Key(f.Genre))
		h.addContextArtist(f)
	}
	for _, seed := range w.selected {
		h.artistIDs = append(h.artistIDs, seed.ArtistMBIDs...)
		h.direct = append(h.direct, seed.RelatedMBIDs...)
		h.albums = append(h.albums, seed.Groups()...)
		h.neighbors = append(h.neighbors, seed.Neighbors...)
	}
	for _, seed := range w.personal {
		ids := &h.importIDs
		if seed.FromLibrary {
			ids = &h.libraryIDs
		}
		*ids = append(*ids, seed.ArtistMBIDs...)
		*ids = append(*ids, seed.Neighbors...)
		*ids = append(*ids, seed.RelatedMBIDs...)
		*ids = append(*ids, seed.Groups()...)
	}
	for _, artist := range w.profile.Artists {
		name := taste.Key(artist.Sample.Artist)
		if !artist.FromLibrary {
			h.imports = append(h.imports, name)
			continue
		}
		h.library = append(h.library, name)
		if artist.LoneSave {
			h.loneArtists = append(h.loneArtists, name)
			h.loneTitles = append(h.loneTitles, taste.Key(artist.Sample.Title))
		}
	}
	return h
}

// A selected track need not have a published recording. Carry the actual
// owned seed evidence into retrieval, not just the resolved catalog seeds.
func (h *radioHints) addContextArtist(f radio.Features) {
	if f.VerifiedArtistID != uuid.Nil {
		h.artistIDs = append(h.artistIDs, f.VerifiedArtistID.String())
	}
	h.addCredit(f.Artist, f.VerifiedArtistID != uuid.Nil)
}

// An unlinked candidate can match any usable credit. A verified candidate
// needs either an ID match or an unlinked credit on the other side.
func (h *radioHints) addCredit(raw string, verified bool) {
	if name := radio.ArtistCredit(raw); name != "" {
		h.credits = append(h.credits, name)
		if !verified {
			h.unverified = append(h.unverified, name)
		}
	}
}

func (w *radioWindow) personalize(c *radio.Candidate, rec catalog.Record) {
	f := &c.Features
	f.ConsiderPlaylist(w.groups)
	loneSave := c.ID > 0 && w.profile.IsLoneSave(c.Artist, c.Title)
	if !loneSave {
		f.Preference = w.profile.Affinity(c.Artist, c.Title)
		f.LibraryMatch = w.profile.LibraryArtist(c.Artist)
	}
	if rec.MBID == "" {
		return
	}
	for _, seed := range w.selected {
		f.Connections[seed.Position], _, _ = seed.Connection(rec)
	}
	for _, seed := range w.personal {
		if loneSave && (seed.MBID == rec.MBID || taste.Key(seed.Artist) == taste.Key(c.Artist)) {
			continue // the same credit can also return as an artist-only seed
		}
		score, _, _ := seed.Connection(rec)
		if score > 0 && seed.FromLibrary {
			f.LibraryMatch = true
		}
		f.Preference = max(f.Preference, score*10)
	}
}
