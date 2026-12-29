package discovery

import (
	"context"
	"encoding/json"
	"errors"
	"slices"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
	"github.com/openmusicplayer/backend/internal/taste"
)

type TasteProvider interface {
	SearchTasteMatch(context.Context, string, string, func(context.Context) error) ([]musicbrainz.LocalRecording, error)
	SearchTasteRecordings(context.Context, []uuid.UUID, time.Time, time.Time, func(context.Context) error) ([]musicbrainz.LocalRecording, error)
}

type TasteService struct {
	repo     *db.CatalogRepository
	provider TasteProvider
	daily    radarDailyStore
}

func NewTasteService(database *db.DB, provider TasteProvider) *TasteService {
	return &TasteService{repo: db.NewCatalogRepository(database), provider: provider, daily: radarDailyStore{database: database, namespace: taste.DailySource}}
}

func (s *TasteService) admission(user uuid.UUID, revision string) func(context.Context) error {
	return func(ctx context.Context) error {
		// Never hold the shared provider slot for a slow database read.
		check, cancel := context.WithTimeout(ctx, 500*time.Millisecond)
		defer cancel()
		return s.repo.CheckTasteOnline(check, user, revision)
	}
}

// Only the explicitly reviewed samples leave this server. Don't promote this
// evidence to a verified recording, or silently change a user's existing links.
func (s *TasteService) Match(ctx context.Context, user uuid.UUID, revision string) (taste.Profile, error) {
	p, err := s.repo.Taste(ctx, user)
	if err != nil {
		return taste.Profile{}, err
	}
	if p.Revision != revision || len(p.Songs) == 0 || len(p.OnlineArtists) != 0 {
		return taste.Profile{}, catalog.ErrChanged
	}
	var ids []string
	for _, sample := range p.Summary().Samples {
		if err = s.repo.CheckTasteOnline(ctx, user, revision); err != nil {
			return taste.Profile{}, err
		}
		matches, err := s.provider.SearchTasteMatch(ctx, sample.Title, sample.Artist, s.admission(user, revision))
		if errors.Is(err, catalog.ErrChanged) {
			return taste.Profile{}, err
		}
		if err != nil {
			return taste.Profile{}, catalog.ErrUnavailable
		}
		if id := matchingArtist(sample, matches); id != "" && !slices.Contains(ids, id) {
			ids = append(ids, id)
		}
	}
	if err = s.repo.CheckTasteOnline(ctx, user, revision); err != nil {
		return taste.Profile{}, err
	}
	return s.repo.LinkTaste(ctx, user, revision, ids)
}

func matchingArtist(sample taste.Song, matches []musicbrainz.LocalRecording) string {
	var id string
	for _, m := range matches {
		if taste.Key(m.Title) != taste.Key(sample.Title) || taste.Key(m.Artist) != taste.Key(sample.Artist) {
			continue
		}
		if !catalog.ValidID(m.ID) || !catalog.ValidID(m.ArtistID) || (id != "" && id != m.ArtistID) {
			return ""
		}
		id = m.ArtistID
	}
	return id
}

type tasteSnapshot struct {
	Revision string             `json:"revision"`
	Rows     []catalog.Identity `json:"rows"`
}

// A cache miss, a second device or changing the import does not buy another
// daily attempt. Failed and expired snapshots never stand in for a fresh one.
func (s *TasteService) Picks(ctx context.Context, user uuid.UUID, p taste.Profile, now time.Time) (taste.Picks, error) {
	state, err := s.daily.begin(ctx, user)
	if err != nil {
		return taste.Picks{}, err
	}
	var snapshot tasteSnapshot
	switch {
	case state.admitted:
		finished := false
		defer func() {
			if !finished {
				// A personal lookup failure never authorizes Radar's index fallback.
				_ = s.daily.finish(context.WithoutCancel(ctx), user, state.token, "failed", "", false)
			}
		}()
		snapshot, err = s.fetch(ctx, user, p, now)
		if err != nil {
			if errors.Is(err, catalog.ErrChanged) || ctx.Err() != nil {
				return taste.Picks{}, err
			}
			return taste.Empty(p.Revision, "musicbrainz", "cooldown"), nil
		}
		data, err := json.Marshal(snapshot)
		if err != nil {
			return taste.Picks{}, err
		}
		if err = s.daily.finish(ctx, user, state.token, "ready", string(data), false); err != nil {
			return taste.Picks{}, err
		}
		finished = true
	case state.phase == "pending" && state.active:
		return taste.Empty(p.Revision, "musicbrainz", "pending"), nil
	case state.phase != "ready":
		return taste.Empty(p.Revision, "musicbrainz", "cooldown"), nil
	default:
		if json.Unmarshal([]byte(state.data), &snapshot) != nil || len(snapshot.Rows) > 160 || snapshot.Revision != p.Revision {
			return taste.Picks{}, catalog.ErrUnavailable
		}
	}
	return s.repo.OnlinePicks(ctx, user, p.Revision, snapshot.Rows, now)
}

func (s *TasteService) fetch(ctx context.Context, user uuid.UUID, p taste.Profile, now time.Time) (tasteSnapshot, error) {
	ids := make([]uuid.UUID, len(p.OnlineArtists))
	for i, id := range p.OnlineArtists {
		if !catalog.ValidID(id) {
			return tasteSnapshot{}, catalog.ErrInvalid
		}
		ids[i] = uuid.MustParse(id)
	}
	var rows []musicbrainz.LocalRecording
	for _, window := range [][2]time.Time{{now.AddDate(0, 0, 1-taste.ReleaseDays), now}, {}} {
		if err := s.repo.CheckTasteOnline(ctx, user, p.Revision); err != nil {
			return tasteSnapshot{}, err
		}
		page, err := s.provider.SearchTasteRecordings(ctx, ids, window[0], window[1], s.admission(user, p.Revision))
		if errors.Is(err, catalog.ErrChanged) {
			return tasteSnapshot{}, err
		}
		if err != nil || len(page) > 80 {
			return tasteSnapshot{}, catalog.ErrUnavailable
		}
		rows = append(rows, page...)
	}
	if err := s.repo.CheckTasteOnline(ctx, user, p.Revision); err != nil {
		return tasteSnapshot{}, err
	}
	return tasteSnapshot{Revision: p.Revision, Rows: tasteRecordings(p, rows)}, nil
}

func tasteRecordings(p taste.Profile, rows []musicbrainz.LocalRecording) []catalog.Identity {
	seen := make(map[string]musicbrainz.LocalRecording)
	conflict := make(map[string]bool)
	for _, r := range rows {
		if prior, ok := seen[r.ID]; ok && (prior.ArtistID != r.ArtistID || prior.FirstReleaseDate != r.FirstReleaseDate || prior.Title != r.Title) {
			conflict[r.ID] = true
		}
		seen[r.ID] = r
	}
	out := []catalog.Identity{}
	for _, r := range rows {
		if conflict[r.ID] || !radarID(r.ID) || !slices.Contains(p.OnlineArtists, r.ArtistID) || !radarText(r.Artist) || !radarText(r.Title) {
			continue
		}
		conflict[r.ID] = true
		if _, _, _, ok := radarDate(r.FirstReleaseDate); !ok && r.FirstReleaseDate != "" {
			continue
		}
		entry := catalog.Identity{Kind: catalog.Song, MBID: r.ID, Artist: r.Artist, ArtistMBIDs: []string{r.ArtistID}, Title: r.Title, ReleaseDate: r.FirstReleaseDate}
		if r.DurationMS > 0 && r.DurationMS <= 2147483647 {
			entry.DurationMS = r.DurationMS
		}
		// Bound the full persisted pool even after JSON escaping.
		if encoded, err := json.Marshal(entry); err == nil && len(encoded) <= 1500 {
			out = append(out, entry)
		}
	}
	return out
}
