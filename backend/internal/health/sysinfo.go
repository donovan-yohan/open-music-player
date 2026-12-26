package health

import (
	"encoding/json"
	"net/http"
	"time"
)

// SysInfo identifies the running build and how long this process has been up.
// It is served without authentication, so keep hosts, paths and configuration out.
type SysInfo struct {
	Commit        string `json:"commit"`
	StartedAt     string `json:"startedAt"`
	Uptime        string `json:"uptime"`
	UptimeSeconds int64  `json:"uptimeSeconds"`
}

// SysInfo reports the running build at now.
func (c *Checker) SysInfo(now time.Time) SysInfo {
	commit := c.commit
	if commit == "" {
		commit = "unknown"
	}
	uptime := now.Sub(c.startedAt).Truncate(time.Second)
	return SysInfo{
		Commit:        commit,
		StartedAt:     c.startedAt.UTC().Format(time.RFC3339),
		Uptime:        uptime.String(),
		UptimeSeconds: int64(uptime.Seconds()),
	}
}

// SysInfoHandler answers from memory, so it works while dependencies are down.
func (h *Handler) SysInfoHandler(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	_ = json.NewEncoder(w).Encode(h.checker.SysInfo(time.Now()))
}
