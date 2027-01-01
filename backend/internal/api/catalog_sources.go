package api

import (
	"context"
	"errors"
	"net/http"
	"reflect"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/db"
)

// Public URLs can disappear after discovery. To reject one we require proof it
// was presented to this account for this recording, not a second remote query.
// This bounded process-local receipt is not a media capability or a play log.
type presentation struct {
	user              uuid.UUID
	recording, source string
}
type presentationReceipt struct {
	expires time.Time
	label   string
}

// Only a display hint survives a deliberate rejection, never an instruction
// to open, fetch or trust a link that may disappear by the time it is undone.
func sourceHint(s catalog.Source) string {
	if s.Provider == "youtube" {
		if _, video, ok := strings.Cut(s.URL, "?v="); ok {
			return "YouTube · " + video
		}
	}
	if s.Provider == "soundcloud" {
		label := "SoundCloud · " + strings.TrimPrefix(s.URL, "https://soundcloud.com/")
		if len(label) <= 192 {
			return label
		}
		return "SoundCloud · " + s.SourceID[:8]
	}
	return "Catalog copy · " + s.SourceID[:8]
}

type presentedSources struct {
	mu       sync.Mutex
	receipts map[presentation]presentationReceipt
}

func (p *presentedSources) record(user uuid.UUID, reply catalog.Sources) {
	p.mu.Lock()
	defer p.mu.Unlock()
	now := time.Now()
	if p.receipts == nil {
		p.receipts = make(map[presentation]presentationReceipt)
	}
	if len(p.receipts) > 4096-len(reply.Sources) {
		for k, receipt := range p.receipts {
			if !receipt.expires.After(now) {
				delete(p.receipts, k)
			}
		}
	}
	for _, s := range reply.Sources {
		if s.Match == "owned" || !catalog.ValidID(s.SourceID) {
			continue
		}
		if len(p.receipts) >= 4096 {
			for k := range p.receipts {
				delete(p.receipts, k)
				break
			}
		}
		p.receipts[presentation{user, reply.Recording.MBID, s.SourceID}] = presentationReceipt{now.Add(30 * time.Minute), sourceHint(s)}
	}
}
func (p *presentedSources) label(key presentation) (string, bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	receipt, ok := p.receipts[key]
	return receipt.label, ok && time.Now().Before(receipt.expires)
}

func (h *CatalogHandlers) sources(_ http.ResponseWriter, r *http.Request, user uuid.UUID) (any, error) {
	q, err := catalogQuery(r, "lookup", "indexRef")
	if err != nil || q.Has("lookup") && q.Get("lookup") != "providers" {
		return nil, catalog.ErrInvalid
	}
	mbid := r.PathValue("mb_id")
	ref := q.Get("indexRef")
	var extra []catalog.Source
	var observed *catalog.Record
	var offer *db.RadioLookup
	var partial bool
	if ref != "" || q.Has("lookup") {
		record, err := h.sourceRecord(r.Context(), catalog.Song, mbid, ref)
		if ref == "" && errors.Is(err, catalog.ErrNotFound) {
			offer, err = h.Pool.OfferedRecord(r.Context(), user, mbid)
			if err != nil {
				return nil, err
			}
			record = offer.Record
		} else if err != nil {
			return nil, err
		}
		observed = &record
	}
	if q.Has("lookup") {
		if h.Lookup == nil {
			partial = true
		} else {
			ctx, cancel := context.WithTimeout(r.Context(), 9*time.Second)
			defer cancel()
			extra, partial = h.Lookup(ctx, *observed)
		}
	}
	var reply catalog.Sources
	peerLookup := true
	if ref == "" {
		reply, err = h.Repository.Sources(r.Context(), user, mbid, observed, extra)
		peerLookup = err == nil
		if offer != nil {
			offer.Links = extra
		} else if observed != nil && err != nil {
			// Never apply a vanished publication's results to a household offer.
			return nil, err
		}
		reply, err = h.Pool.Presented(r.Context(), user, mbid, reply, err, offer)
	} else {
		reply, err = h.Repository.IndexSources(r.Context(), user, *observed, ref, extra)
	}
	if err != nil {
		return nil, err
	}
	reply.Partial = partial
	if peerLookup {
		reply.SoulseekSearchID = h.peerSelection(user, reply.Recording.Identity, ref)
	}
	if ref == "" {
		h.presented.record(user, reply)
	}
	return reply, nil
}

func (h *CatalogHandlers) reject(w http.ResponseWriter, r *http.Request, user uuid.UUID) (any, error) {
	var id string
	if _, err := catalogBody(w, r, map[string]any{"sourceId": &id}); err != nil || !catalog.ValidID(id) {
		return nil, catalog.ErrInvalid
	}
	mbid := r.PathValue("mb_id")
	label, ok := h.presented.label(presentation{user, mbid, id})
	if !ok {
		return nil, catalog.ErrChanged
	}
	if err := h.Repository.Reject(r.Context(), user, mbid, id, label); err != nil {
		return nil, err
	}
	return map[string]any{"mbid": mbid, "sourceId": id, "rejected": true}, nil
}

func (h *CatalogHandlers) restore(w http.ResponseWriter, r *http.Request, user uuid.UUID) (any, error) {
	var source, rejection string
	if _, err := catalogBody(w, r, map[string]any{"sourceId": &source, "rejectionId": &rejection}); err != nil {
		return nil, catalog.ErrInvalid
	}
	mbid := r.PathValue("mb_id")
	if err := h.Repository.RestoreSource(r.Context(), user, mbid, source, rejection); err != nil {
		return nil, err
	}
	return map[string]any{"mbid": mbid, "sourceId": source, "rejectionId": rejection, "rejected": false}, nil
}

func (h *CatalogHandlers) offers(_ http.ResponseWriter, r *http.Request, _ uuid.UUID) (any, error) {
	q, err := catalogQuery(r, "indexRef")
	if err != nil {
		return nil, catalog.ErrInvalid
	}
	if h.Offers == nil {
		return nil, catalog.ErrUnavailable
	}
	album, err := h.sourceRecord(r.Context(), catalog.Album, r.PathValue("mb_id"), q.Get("indexRef"))
	if err != nil {
		return nil, err
	}
	if album.Artist == "" {
		return nil, catalog.ErrNotFound
	}
	items, partial, err := h.Offers(r.Context(), album.Artist, album.Title)
	if err != nil {
		return nil, catalog.ErrUnavailable
	}
	current, err := h.sourceRecord(r.Context(), catalog.Album, album.MBID, q.Get("indexRef"))
	if err != nil {
		return nil, err
	}
	if !reflect.DeepEqual(album.Identity, current.Identity) {
		return nil, catalog.ErrChanged
	}
	if items == nil {
		items = []ReleaseOffer{}
	}
	return struct {
		Offers  []ReleaseOffer `json:"offers"`
		Partial bool           `json:"partial"`
	}{items, partial}, nil
}
