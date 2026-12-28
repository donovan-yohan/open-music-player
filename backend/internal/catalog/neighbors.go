package catalog

import "time"

// The similar-recordings model is not the similar-artists model. Pin it both
// on acquisition and on read; a default change must not mix models in radio.
const RecordingAlgorithm = "session_based_days_7500_session_300_contribution_5_threshold_15_limit_50_skip_30_top_n_listeners_1000"

type RecordingNeighbors struct {
	MBID        string
	Related     []string // highest similarity first
	RetrievedAt time.Time
}

func (n RecordingNeighbors) Valid() bool {
	if !ValidID(n.MBID) || n.RetrievedAt.IsZero() || n.Related == nil || len(n.Related) > 100 {
		return false
	}
	seen := map[string]bool{n.MBID: true}
	for _, id := range n.Related {
		if !ValidID(id) || seen[id] {
			return false
		}
		seen[id] = true
	}
	return true
}
