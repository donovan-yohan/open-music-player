package api

import (
	"context"
	"errors"
	"net/http"
	"net/url"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/stems"
)

type stemsPlaybackPublicationRepository interface {
	WithStemsPlaybackPublication(context.Context, uuid.UUID, int64, db.StemsIdentity, string, func(context.Context, db.StemsPlaybackPublication) error) error
}

var _ stemsPlaybackPublicationRepository = (*db.TrackStemsRepository)(nil)

func (h *StemsHandlers) getStemsForPlaybackRevision(w http.ResponseWriter, r *http.Request, query url.Values, revisions []string) {
	user, trackID, ok := h.stemsCaller(w, r, false)
	if !ok {
		return
	}
	urls := query.Get("includeUrls")
	if len(revisions) != 1 || !stems.ValidSHA256(revisions[0]) || len(query["channelSet"]) > 1 ||
		len(query["includeUrls"]) > 1 || (urls != "" && urls != "0" && urls != "1") {
		writeLibraryError(w, http.StatusBadRequest, "INVALID_REQUEST", "expected one canonical playback source revision")
		return
	}
	identity, ok := resolveStemsIdentity(w, query.Get("channelSet"))
	if !ok {
		return
	}
	repo, ok := h.stemsRepo.(stemsPlaybackPublicationRepository)
	if !ok || h.storage == nil {
		writeLibraryError(w, http.StatusServiceUnavailable, "STEMS_REVISION_UNAVAILABLE", "playback revision verification is unavailable")
		return
	}
	// Nothing is written (including presigns) until the database validates
	// that all of the original rows are still current and commits the fence.
	var response StemsStatusResponse
	err := repo.WithStemsPlaybackPublication(r.Context(), user.UserID, trackID, identity, revisions[0],
		func(ctx context.Context, snapshot db.StemsPlaybackPublication) error {
			row := &snapshot.Row
			if row.Status != db.StemsStatusReady {
				return &stemStatusProblem{http.StatusConflict, "STEMS_NOT_READY", "current stem publication is not ready"}
			}
			if row.SourceStorageKey != snapshot.StorageKey || row.Generation <= 0 || row.AttemptID == "" ||
				row.TrackID != trackID || row.ChannelSet != identity.ChannelSet || row.StemModelVersion != identity.StemModelVersion || row.SchemaVersion != stems.SchemaVersion {
				return invalidStemPublication()
			}
			manifest, members, problem := validateStemPublication(row, trackID, identity, snapshot.StorageKey, snapshot.SourceHash)
			if problem != nil {
				return problem
			}
			// Match the same size predicate used by /playback/urls. ETag is not
			// source identity, and only the canonical create-only key is read.
			info, statErr := h.storage.StatObject(ctx, snapshot.StorageKey)
			// Expired IO cannot establish that the stored object changed.
			if err := ctx.Err(); err != nil {
				return err
			}
			if statErr != nil || info == nil || info.Size != snapshot.Size {
				return &stemStatusProblem{http.StatusConflict, "STEMS_SOURCE_CHANGED", "stored playback object is unavailable or changed"}
			}
			response = newStemsStatusResponse(row)
			// Project descriptors from the validated worker manifest, not a
			// separate status-artifacts representation. This is provenance only.
			response.Artifacts = manifest.Artifacts
			response.PublicationSourceRevision = snapshot.Revision
			if urls == "1" {
				response.MemberDownloads, problem = h.signStemMembers(ctx, members)
			}
			// Give the revision budget precedence over member Stat/presign
			// results without changing the unscoped signing contract.
			if err := ctx.Err(); err != nil {
				return err
			}
			if problem != nil {
				return problem
			}
			return nil
		})
	if err != nil {
		var problem *stemStatusProblem
		switch {
		case errors.As(err, &problem):
			problem.write(w)
		case errors.Is(err, db.ErrTrackNotFound):
			writeLibraryError(w, http.StatusNotFound, "TRACK_NOT_FOUND", "track or publication not found")
		case errors.Is(err, db.ErrStemsPlaybackRevisionMismatch):
			writeLibraryError(w, http.StatusConflict, "STEMS_SOURCE_CHANGED", "stored playback revision unavailable or changed")
		case errors.Is(err, db.ErrStemsPublicationChanged):
			writeLibraryError(w, http.StatusConflict, "STEMS_PUBLICATION_CHANGED", "publication no longer current")
		case errors.Is(err, db.ErrStemsPlaybackPublicationBusy):
			writeLibraryError(w, http.StatusServiceUnavailable, "STEMS_REVISION_BUSY", "playback revision verification is busy")
		default:
			writeLibraryError(w, http.StatusServiceUnavailable, "STEMS_REVISION_UNAVAILABLE", "playback revision verification is unavailable")
		}
		return
	}
	writeLibraryJSON(w, http.StatusOK, response)
}
