package db

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"time"

	"github.com/google/uuid"
)

// CatalogMembership is a committed membership acknowledgement, not a media grant.
type CatalogMembership struct {
	RecordingMBID string    `json:"recordingMbid"`
	UserID        uuid.UUID `json:"userId"`
	TrackID       int64     `json:"trackId"`
	Status        string    `json:"status"`
	AddedAt       time.Time `json:"addedAt"`
}

type CatalogMembershipRefusal string

func (e CatalogMembershipRefusal) Error() string { return string(e) }

const (
	CatalogTargetUnavailable CatalogMembershipRefusal = "TARGET_UNAVAILABLE"
	CatalogTargetMismatch    CatalogMembershipRefusal = "TARGET_MISMATCH"
	CatalogNeedsReview       CatalogMembershipRefusal = "NEEDS_REVIEW"
)

// AddCatalogMembership locks only the selected shared track FOR UPDATE: unlike
// KEY SHARE, this excludes non-key MBID/verification updates through membership
// commit. Private rows are absent for every caller. The following READ COMMITTED
// statement requires exactly one matching shared row at its own snapshot.
// Concurrent new competing evidence after that snapshot is not excluded;
// later resolver reads may therefore report ambiguity. No predicate-lock claim is
// made. The selected identity remains protected, regardless of other writers.
func (r *LibraryRepository) AddCatalogMembership(ctx context.Context, userID, recordingID uuid.UUID, trackID int64) (CatalogMembership, error) {
	result := CatalogMembership{RecordingMBID: recordingID.String(), UserID: userID, TrackID: trackID, Status: "member"}
	if userID == uuid.Nil || recordingID == uuid.Nil || trackID <= 0 {
		return CatalogMembership{}, fmt.Errorf("non-nil user/recording and positive track required")
	}
	tx, err := r.db.BeginTx(ctx, &sql.TxOptions{Isolation: sql.LevelReadCommitted})
	if err != nil {
		return CatalogMembership{}, fmt.Errorf("begin catalog membership: %w", err)
	}
	defer tx.Rollback()
	var recording uuid.NullUUID
	var verified bool
	err = tx.QueryRowContext(ctx, `SELECT mb_recording_id, mb_verified FROM tracks WHERE id=$1 AND private_owner_id IS NULL AND source_type IS DISTINCT FROM 'catalog' FOR UPDATE`, trackID).Scan(&recording, &verified)
	if errors.Is(err, sql.ErrNoRows) {
		return CatalogMembership{}, CatalogTargetUnavailable
	}
	if err != nil {
		return CatalogMembership{}, fmt.Errorf("lock catalog target: %w", err)
	}
	if !recording.Valid || recording.UUID != recordingID {
		return CatalogMembership{}, CatalogTargetMismatch
	}
	if !verified {
		return CatalogMembership{}, CatalogNeedsReview
	}
	var ambiguous bool
	if err = tx.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM tracks WHERE mb_recording_id=$1 AND id<>$2 AND private_owner_id IS NULL AND source_type IS DISTINCT FROM 'catalog')`, recordingID, trackID).Scan(&ambiguous); err != nil {
		return CatalogMembership{}, fmt.Errorf("check catalog evidence: %w", err)
	}
	if ambiguous {
		return CatalogMembership{}, CatalogNeedsReview
	}
	// Atomically retain and lock an existing membership through commit. Only
	// added_at is assigned to itself: all existing membership fields are preserved.
	// Ordinary removal waits for this commit, but may remove the membership after it.
	if err = tx.QueryRowContext(ctx, `INSERT INTO user_library(user_id,track_id) VALUES ($1,$2) ON CONFLICT (user_id,track_id) DO UPDATE SET added_at=user_library.added_at RETURNING added_at`, userID, trackID).Scan(&result.AddedAt); err != nil {
		return CatalogMembership{}, fmt.Errorf("insert catalog membership: %w", err)
	}
	if err = tx.Commit(); err != nil {
		return CatalogMembership{}, fmt.Errorf("commit catalog membership: %w", err)
	}
	return result, nil
}
