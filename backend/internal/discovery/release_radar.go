package discovery

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/metadataindex"
	"github.com/openmusicplayer/backend/internal/musicbrainz"
)

const RadarPolicy = "recording-radar-v1"
const RadarVarietyPolicy = "recording-radar-v2"

type RadarDate struct {
	Raw       string `json:"raw"`
	Precision string `json:"precision"`
}
type RadarSong struct {
	DurationMS              int       `json:"-"` // Only available on the publishing read.
	ArtistMBIDs             []string  `json:"-"` // Provider order, not just the selected seeds.
	RecordingMbid           string    `json:"recordingMbid"`
	Title                   string    `json:"title"`
	Artist                  string    `json:"artist"`
	CreditedSeedArtistMbids []string  `json:"creditedSeedArtistMbids"`
	FirstRelease            RadarDate `json:"firstRelease"`
	ReleaseGroupMbid        string    `json:"releaseGroupMbid,omitempty"`
	ReleaseMbid             string    `json:"releaseMbid,omitempty"`
}
type RadarWindows struct {
	ListenSince  time.Time `json:"listenSince"`
	ReleaseSince string    `json:"releaseSince"`
	Through      string    `json:"through"`
	ListenDays   int       `json:"listenDays"`
	ReleaseDays  int       `json:"releaseDays"`
}
type RadarBounds struct {
	Seeds             int `json:"seeds"`
	Pages             int `json:"pages"`
	PageSize          int `json:"pageSize"`
	RawCandidates     int `json:"rawCandidates"`
	Items             int `json:"items"`
	DeadlineSeconds   int `json:"deadlineSeconds"`
	ProviderPageBytes int `json:"providerPageBytes"`
	ResponseBytes     int `json:"responseBytes"`
	RetriesPerPage    int `json:"retriesPerPage"`
}
type RadarCoverage struct {
	Partial               bool     `json:"partial"`
	Reasons               []string `json:"reasons"`
	ProviderStatus        string   `json:"providerStatus"`
	SeedsAvailable        *int     `json:"seedsAvailable"`
	SeedsSelected         int      `json:"seedsSelected"`
	UnresolvedSeedTracks  *int     `json:"unresolvedSeedTracks"`
	ServerEvents          *int     `json:"serverEvents"`
	UnlinkedLibraryTracks *int     `json:"unlinkedLibraryTracks"`
	PagesFetched          int      `json:"pagesFetched"`
	KnownTotal            *int     `json:"knownTotal"`
	Retrieved             int      `json:"retrieved"`
	Deduped               int      `json:"deduped"`
	DateRejected          int      `json:"dateRejected"`
	IdentityRejected      int      `json:"identityRejected"`
	OwnedExcluded         *int     `json:"ownedExcluded"`
	Returned              int      `json:"returned"`
	IdentityScope         string   `json:"identityScope"`
	DeviceLocalCoverage   string   `json:"deviceLocalCoverage"`
}
type RadarPage struct {
	JustPublished       bool          `json:"-"` // Only available on the publishing read.
	PolicyVersion       string        `json:"policyVersion"`
	GeneratedAt         time.Time     `json:"generatedAt"`
	CalendarZone        string        `json:"calendarZone"`
	EffectiveWindows    RadarWindows  `json:"effectiveWindows"`
	EffectiveBounds     RadarBounds   `json:"effectiveBounds"`
	SelectedArtistMbids []string      `json:"selectedArtistMbids"`
	Items               []RadarSong   `json:"items"`
	Coverage            RadarCoverage `json:"coverage"`
	IndexAsOf           *time.Time    `json:"indexAsOf,omitempty"`
}
type RadarSeedReader interface {
	RecentArtistSeeds(context.Context, uuid.UUID, time.Time, time.Time, int) (db.RadarSeeds, error)
}
type RadarMembershipReader interface {
	OwnedRecordingIDs(context.Context, uuid.UUID, []uuid.UUID) (map[uuid.UUID]bool, error)
}
type RadarCatalog interface {
	SearchTracks(context.Context, string, int, int, bool) (*musicbrainz.SearchResponse[musicbrainz.TrackResult], error)
}
type RadarService struct {
	seeds      RadarSeedReader
	membership RadarMembershipReader
	catalog    RadarCatalog
	daily      *radarDailyStore
	index      *metadataindex.Index
}

// NewRadarService constructs the bounded computation, without automatic daily
// admission. Serving composition must use NewDailyRadarService.
func NewRadarService(seeds RadarSeedReader, membership RadarMembershipReader, catalog RadarCatalog) *RadarService {
	return &RadarService{seeds: seeds, membership: membership, catalog: catalog}
}

// WithMetadataIndex adds an independent read-only source, never a writer of
// daily provider successes or a replacement for membership verification.
func (s RadarService) WithMetadataIndex(index *metadataindex.Index) *RadarService {
	s.index = index
	return &s
}

func (s *RadarService) Read(ctx context.Context, user uuid.UUID, now time.Time) (RadarPage, error) {
	return s.ReadWithOrdering(ctx, user, now, RadarPolicy)
}

// ReadWithOrdering changes only the response projection. Daily admission and
// stored candidates always retain the legacy policy and date/ID interpretation.
func (s *RadarService) ReadWithOrdering(ctx context.Context, user uuid.UUID, now time.Time, policy string) (RadarPage, error) {
	if policy != RadarPolicy && policy != RadarVarietyPolicy {
		return RadarPage{}, fmt.Errorf("unsupported radar ordering")
	}
	if user == uuid.Nil {
		return RadarPage{}, fmt.Errorf("radar requires account")
	}
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	if s.daily != nil {
		return s.readDaily(ctx, user, now, policy)
	}
	page, err := s.candidates(ctx, user, now)
	if err != nil {
		return page, err
	}
	return s.filterMembership(ctx, user, page, policy)
}

// candidates caches metadata eligibility, never an account ownership verdict.
func (s *RadarService) candidates(ctx context.Context, user uuid.UUID, now time.Time) (RadarPage, error) {
	page, _, err := s.collect(ctx, user, now, nil)
	return page, err
}

// collect uses the same recording/credit/date checks for both sources. The
// second return value is evidence of provider failure, not a seed or DB error.
func (s *RadarService) collect(ctx context.Context, user uuid.UUID, now time.Time, local *metadataindex.Index) (RadarPage, bool, error) {
	now = now.UTC()
	today := time.Date(now.Year(), now.Month(), now.Day(), 0, 0, 0, 0, time.UTC)
	since := today.AddDate(0, 0, -90)
	page := RadarPage{PolicyVersion: RadarPolicy, GeneratedAt: now, CalendarZone: "UTC", EffectiveWindows: RadarWindows{now.AddDate(0, 0, -90), since.Format("2006-01-02"), today.Format("2006-01-02"), 90, 90}, EffectiveBounds: RadarBounds{5, 2, 100, 200, 20, 15, 1048576, 262144, 1}, SelectedArtistMbids: []string{}, Items: []RadarSong{}, Coverage: RadarCoverage{Reasons: []string{}, ProviderStatus: "not_requested", IdentityScope: "identified_server_library", DeviceLocalCoverage: "unresolved"}}
	c := &page.Coverage
	reason := func(code string) {
		c.Partial = true
		for _, v := range c.Reasons {
			if v == code {
				return
			}
		}
		c.Reasons = append(c.Reasons, code)
	}
	seeds, err := s.seeds.RecentArtistSeeds(ctx, user, page.EffectiveWindows.ListenSince, now, 5)
	if err != nil {
		reason("seeds_unavailable")
		return page, false, nil
	}
	c.SeedsAvailable = &seeds.Available
	c.ServerEvents = &seeds.Events
	c.UnresolvedSeedTracks = &seeds.UnresolvedTracks
	c.UnlinkedLibraryTracks = &seeds.UnlinkedLibraryTracks
	if seeds.UnresolvedTracks > 0 || seeds.UnlinkedLibraryTracks > 0 {
		reason("identity_unresolved")
	}
	if seeds.Available > 5 {
		reason("seed_limit")
	}
	selected := map[string]bool{}
	terms := []string{}
	for _, id := range seeds.Artists {
		if id != uuid.Nil && !selected[id.String()] && len(terms) < 5 {
			selected[id.String()] = true
			terms = append(terms, "arid:"+id.String())
		}
	}
	for id := range selected {
		page.SelectedArtistMbids = append(page.SelectedArtistMbids, id)
	}
	sort.Strings(page.SelectedArtistMbids)
	c.SeedsSelected = len(terms)
	if len(terms) == 0 {
		return page, false, nil
	}
	var records []musicbrainz.TrackResult
	var outage bool
	if local == nil {
		query := "(" + strings.Join(terms, " OR ") + ") AND firstreleasedate:[" + since.Format("2006-01-02") + " TO " + today.Format("2006-01-02") + "]"
		records, outage = s.recordings(ctx, query, c, reason)
	} else {
		matches, err := local.Recent(ctx, page.SelectedArtistMbids, since, today, page.EffectiveBounds.RawCandidates)
		if err != nil {
			return RadarPage{}, false, err
		}
		stamp := local.Info().AsOf
		page.IndexAsOf = &stamp
		c.ProviderStatus = "unavailable"
		reason("provider_unavailable")
		if matches.More {
			reason("catalog_budget")
		} else {
			n := len(matches.Rows)
			c.KnownTotal = &n
		}
		for i, row := range matches.Rows {
			if i%page.EffectiveBounds.PageSize == 0 {
				c.PagesFetched++
			}
			// Only the credited IDs feed eligibility. Do not trigger remote
			// artwork fetches or imply knowledge of a concrete edition.
			track := musicbrainz.TrackResult{MBID: row.MBID, Title: row.Title, Artist: row.Artist, Duration: row.DurationMS, FirstReleaseDate: row.ReleaseDate}
			for _, id := range row.ArtistMBIDs {
				track.ArtistCredits = append(track.ArtistCredits, musicbrainz.ArtistCredit{MBID: id})
			}
			records = append(records, track)
		}
	}
	candidates := map[string]musicbrainz.TrackResult{}
	conflicts := map[string]bool{}
	for _, row := range records {
		c.Retrieved++
		if !radarID(row.MBID) {
			c.IdentityRejected++
			reason("identity_omissions")
			continue
		}
		if prior, ok := candidates[row.MBID]; ok {
			if prior.FirstReleaseDate != row.FirstReleaseDate {
				conflicts[row.MBID] = true
			}
			continue
		}
		candidates[row.MBID] = row
	}
	c.Deduped = len(candidates)
	type dated struct {
		song  RadarSong
		start time.Time
	}
	eligible := []dated{}
	for id, row := range candidates {
		credits := []string{}
		for _, credit := range row.ArtistCredits {
			if radarID(credit.MBID) && selected[credit.MBID] {
				if !containsRadar(credits, credit.MBID) {
					credits = append(credits, credit.MBID)
				}
			}
		}
		sort.Strings(credits)
		if conflicts[id] || len(credits) == 0 || !radarText(row.Title) || !radarText(row.Artist) {
			c.IdentityRejected++
			reason("identity_omissions")
			continue
		}
		if row.ArtistCreditsTruncated {
			reason("identity_omissions")
		}
		date, start, end, ok := radarDate(row.FirstReleaseDate)
		// A full-day date may be today. A month/year must have fully elapsed,
		// including when this is the interval's final calendar day.
		if !ok || start.Before(since) || end.After(today) || (date.Precision != "day" && !end.Before(today)) {
			c.DateRejected++
			if !ok || end.After(today) || !end.Before(since) {
				reason("date_omissions")
			}
			continue
		}
		song := RadarSong{RecordingMbid: id, DurationMS: row.Duration, Title: row.Title, Artist: row.Artist, CreditedSeedArtistMbids: credits, FirstRelease: date}
		if !row.ArtistCreditsTruncated {
			for _, credit := range row.ArtistCredits {
				if !radarID(credit.MBID) {
					song.ArtistMBIDs = nil
					break
				}
				song.ArtistMBIDs = append(song.ArtistMBIDs, credit.MBID)
			}
		}
		// Optional search-result associations are metadata, never eligibility or
		// audio authority. Do not enrich or substitute the edition's date.
		if radarID(row.ReleaseGroupMBID) {
			song.ReleaseGroupMbid = row.ReleaseGroupMBID
		}
		if radarID(row.ReleaseID) {
			song.ReleaseMbid = row.ReleaseID
		}
		eligible = append(eligible, dated{song, start})
	}
	sort.Slice(eligible, func(i, j int) bool {
		if !eligible[i].start.Equal(eligible[j].start) {
			return eligible[i].start.After(eligible[j].start)
		}
		return eligible[i].song.RecordingMbid < eligible[j].song.RecordingMbid
	})
	for _, entry := range eligible {
		page.Items = append(page.Items, entry.song)
	}
	return page, outage, nil
}

func (s *RadarService) recordings(ctx context.Context, query string, c *RadarCoverage, reason func(string)) ([]musicbrainz.TrackResult, bool) {
	ctx = musicbrainz.WithRadarReadBudget(ctx)
	if s.index != nil {
		var cancel context.CancelFunc
		ctx, cancel = primaryContext(ctx, 15*time.Second, 2*time.Second)
		defer cancel()
	}
	var records []musicbrainz.TrackResult
	for offset := 0; offset < 200; offset += 100 {
		if ctx.Err() != nil {
			c.ProviderStatus = "timeout"
			reason("timeout")
			return records, offset != 0 && errors.Is(ctx.Err(), context.DeadlineExceeded)
		}
		var response *musicbrainz.SearchResponse[musicbrainz.TrackResult]
		var e error
		if strict, ok := s.catalog.(interactiveTrackCatalog); s.index != nil && ok {
			response, e = strict.SearchInteractiveTracks(ctx, query, 100, offset)
		} else {
			response, e = s.catalog.SearchTracks(ctx, query, 100, offset, false)
		}
		if e != nil || response == nil || response.Stale {
			c.ProviderStatus = "unavailable"
			if ctx.Err() != nil {
				c.ProviderStatus = "timeout"
				reason("timeout")
			} else {
				reason("provider_unavailable")
			}
			return records, e == nil || providerFailed(e)
		}
		if response.Offset != offset || response.Limit != 100 || response.Total < 0 || len(response.Results) > 100 {
			c.ProviderStatus = "unavailable"
			reason("provider_unavailable")
			return records, true
		}
		c.ProviderStatus = "ok"
		c.PagesFetched++
		total := response.Total
		c.KnownTotal = &total
		records = append(records, response.Results...)
		if offset+len(response.Results) >= response.Total {
			break
		}
		if len(response.Results) < 100 {
			reason("catalog_budget")
			break
		}
		if offset == 100 {
			reason("catalog_budget")
		}
	}
	return records, false
}

// Re-run current-account membership on every serve, including a warm cache hit.
// The candidate set retains initially owned songs and rows beyond the first 20,
// allowing imports/removals to change the visible set without a provider read.
func (s *RadarService) filterMembership(ctx context.Context, user uuid.UUID, page RadarPage, policy string) (RadarPage, error) {
	page.PolicyVersion = policy
	candidates := page.Items
	page.Items = []RadarSong{}
	// Never append into a cached coverage slice shared with another projection.
	page.Coverage.Reasons = append([]string{}, page.Coverage.Reasons...)
	c := &page.Coverage
	c.Returned = 0
	if len(candidates) == 0 {
		return page, nil
	}
	ids := make([]uuid.UUID, 0, len(candidates))
	for _, song := range candidates {
		id, err := uuid.Parse(song.RecordingMbid)
		if err != nil || id == uuid.Nil {
			return RadarPage{}, fmt.Errorf("invalid radar cached identity")
		}
		ids = append(ids, id)
	}
	owned, err := s.membership.OwnedRecordingIDs(ctx, user, ids)
	if err != nil || owned == nil {
		c.Partial = true
		c.Reasons = append(c.Reasons, "membership_unavailable")
		return page, nil
	}
	ownedCount := 0
	c.OwnedExcluded = &ownedCount
	unowned := make([]RadarSong, 0, len(candidates))
	for i, song := range candidates {
		if owned[ids[i]] {
			ownedCount++
			continue
		}
		// Sanitize optional metadata on warm snapshots too. Missing or malformed
		// associations must not remove an otherwise eligible recording.
		if !radarID(song.ReleaseGroupMbid) {
			song.ReleaseGroupMbid = ""
		}
		if !radarID(song.ReleaseMbid) {
			song.ReleaseMbid = ""
		}
		unowned = append(unowned, song)
	}
	if policy == RadarVarietyPolicy {
		unowned = radarVariety(unowned)
	}
	if len(unowned) > 20 {
		c.Partial = true
		if !containsRadar(c.Reasons, "result_limit") {
			c.Reasons = append(c.Reasons, "result_limit")
		}
		unowned = unowned[:20]
	}
	page.Items = unowned
	c.Returned = len(page.Items)
	return page, nil
}

// The durable candidate interpretation is always strict v1 date/recording-ID
// order. Refuse corruption rather than emitting reordered v1 or using a corrupt
// baseline index for v2. Legacy snapshots do not require optional associations.
func radarLegacyOrder(songs []RadarSong) bool {
	var prior time.Time
	priorID := ""
	for i, song := range songs {
		date, start, _, ok := radarDate(song.FirstRelease.Raw)
		if !radarID(song.RecordingMbid) || !ok || date.Precision != song.FirstRelease.Precision {
			return false
		}
		if i > 0 && (start.After(prior) || (start.Equal(prior) && song.RecordingMbid <= priorID)) {
			return false
		}
		prior, priorID = start, song.RecordingMbid
	}
	return true
}

func containsRadar(values []string, value string) bool {
	for _, v := range values {
		if v == value {
			return true
		}
	}
	return false
}
func radarID(raw string) bool {
	id, err := uuid.Parse(raw)
	return err == nil && id != uuid.Nil && id.String() == raw
}
func radarText(raw string) bool {
	return utf8.ValidString(raw) && len(raw) > 0 && len(raw) <= 240 && strings.TrimSpace(raw) != "" && !strings.ContainsFunc(raw, unicode.IsControl)
}
func radarDate(raw string) (RadarDate, time.Time, time.Time, bool) {
	layout, precision := "", ""
	switch len(raw) {
	case 4:
		layout = "2006"
		precision = "year"
	case 7:
		layout = "2006-01"
		precision = "month"
	case 10:
		layout = "2006-01-02"
		precision = "day"
	default:
		return RadarDate{}, time.Time{}, time.Time{}, false
	}
	start, err := time.Parse(layout, raw)
	if err != nil || start.Year() < 1 || start.Format(layout) != raw {
		return RadarDate{}, time.Time{}, time.Time{}, false
	}
	end := start
	if precision == "month" {
		end = start.AddDate(0, 1, -1)
	} else if precision == "year" {
		end = start.AddDate(1, 0, -1)
	}
	return RadarDate{raw, precision}, start, end, true
}
