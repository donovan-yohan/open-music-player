package api

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/slskd"
)

// The local snapshot is an alternative to a missing publication, never to a
// storage failure or a missing entry within an active publication.
func (h *CatalogHandlers) checkSourceIndex(ctx context.Context) error {
	if h.MetadataIndex == nil {
		return catalog.ErrNotFound
	}
	_, err := h.Repository.Publication(ctx)
	switch {
	case errors.Is(err, catalog.ErrUnpublished):
		return nil
	case err == nil:
		return catalog.ErrChanged
	default:
		return err
	}
}

func (h *CatalogHandlers) sourceSearch(_ http.ResponseWriter, r *http.Request, _ uuid.UUID) (any, error) {
	s, err := pageQuery(r, false)
	if err != nil || s.ArtistMBID != "" || s.AlbumMBID != "" || s.Kind != catalog.Song && s.Kind != catalog.Album {
		return nil, catalog.ErrInvalid
	}
	if _, err := s.Query(); err != nil {
		return nil, err
	}
	if s.Kind == catalog.Album && h.Offers == nil {
		return nil, catalog.ErrNotFound
	}
	if err := h.checkSourceIndex(r.Context()); err != nil {
		return nil, err
	}
	page, err := h.MetadataIndex.SourceSearch(r.Context(), s.Kind, s.Text, s.Limit, s.Offset)
	if err != nil {
		return nil, err
	}
	page.OffersEnabled = h.Offers != nil
	page.HasMore = page.HasMore && s.Offset+len(page.Results) <= 200
	return page, h.checkSourceIndex(r.Context())
}

func (h *CatalogHandlers) sourceRecord(ctx context.Context, kind, mbid, ref string) (catalog.Record, error) {
	if ref == "" {
		return h.Repository.Record(ctx, kind, mbid)
	}
	if h.MetadataIndex == nil {
		return catalog.Record{}, catalog.ErrChanged
	}
	item, err := h.MetadataIndex.SourceRecord(ctx, kind, mbid, ref)
	if err != nil {
		return catalog.Record{}, err
	}
	return item, h.checkSourceIndex(ctx)
}

type peerResults struct {
	RecordingMBID string          `json:"recordingMbid"`
	SearchID      string          `json:"searchId"`
	Listings      []slskd.Listing `json:"listings"`
	Partial       bool            `json:"partial"`
}

// This is a selection validator, not a grant or the daemon's search ID. A
// different account, changed public credit, or server restart invalidates it.
func (h *CatalogHandlers) peerSelection(user uuid.UUID, identity catalog.Identity, ref string) string {
	if h.PeerSearch == nil || !h.PeerAccounts[user] || !slskd.Eligible(catalog.Record{Identity: identity}) {
		return ""
	}
	data, _ := json.Marshal([]any{user, identity, ref})
	return uuid.NewSHA1(h.selectionNamespace, data).String()
}

func (h *CatalogHandlers) soulseek(w http.ResponseWriter, r *http.Request, user uuid.UUID) (any, error) {
	if h.PeerSearch == nil || !h.PeerAccounts[user] {
		return nil, catalog.ErrNotFound
	}
	var id, ref string
	seen, err := catalogBody(w, r, map[string]any{"searchId": &id, "indexRef": &ref})
	if err != nil || !catalog.ValidID(id) || seen["indexRef"] && ref == "" {
		return nil, catalog.ErrInvalid
	}
	mbid := r.PathValue("mb_id")
	selected := func() (catalog.Record, error) {
		record, err := h.sourceRecord(r.Context(), catalog.Song, mbid, ref)
		if errors.Is(err, catalog.ErrNotFound) {
			return catalog.Record{}, catalog.ErrChanged
		}
		if err != nil {
			return catalog.Record{}, err
		}
		if h.peerSelection(user, record.Identity, ref) != id {
			return catalog.Record{}, catalog.ErrChanged
		}
		return record, nil
	}
	song, err := selected()
	if err != nil {
		return nil, err
	}
	listings, partial, err := h.PeerSearch(r.Context(), song)
	if err != nil || r.Context().Err() != nil {
		return nil, catalog.ErrUnavailable
	}
	if _, err := selected(); err != nil {
		return nil, err
	}
	if listings == nil {
		listings = []slskd.Listing{}
	}
	return peerResults{RecordingMBID: mbid, SearchID: id, Listings: listings, Partial: partial}, nil
}
