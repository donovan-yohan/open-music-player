package db

import (
	"context"
	"log/slog"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
)

// Warm is called after an authenticated fresh edition is accepted. The caller
// supplies only the visible recordings, never a whole discography. Repeated
// reads join work rather than resetting active leases. A superseded pick loses
// its temporary hold naturally; another listener may still be using it.
func (p *RadioPool) Warm(ctx context.Context, user uuid.UUID, edition string, songs []catalog.Record) {
	if p == nil || user == uuid.Nil || edition == "" || len(songs) == 0 || ctx.Err() != nil {
		return
	}
	ctx, cancel := context.WithTimeout(ctx, 750*time.Millisecond)
	defer cancel()
	var enabled bool
	if err := p.db.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM radio_origins WHERE enabled AND expires_at>now())`).Scan(&enabled); err != nil || !enabled {
		return
	}
	// Even a very large release day cannot monopolize the skip/next lanes.
	if _, err := p.offer(ctx, user, songs[:min(len(songs), 32)], true); err != nil && ctx.Err() == nil {
		slog.Warn("Could not queue the current discovery edition")
	}
}
