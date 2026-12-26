package health

import (
	"testing"
	"time"
)

func TestSysInfoReportsCommitAndUptime(t *testing.T) {
	started := time.Date(2026, 12, 25, 3, 0, 0, 0, time.FixedZone("EST", -5*60*60))
	checker := NewChecker(&CheckerConfig{Commit: "abc123", StartedAt: started})
	got := checker.SysInfo(started.Add(26*time.Hour + 3*time.Minute + 4*time.Second + 900*time.Millisecond))
	want := SysInfo{Commit: "abc123", StartedAt: "2026-12-25T08:00:00Z", Uptime: "26h3m4s", UptimeSeconds: 93784}
	if got != want {
		t.Fatalf("SysInfo = %+v, want %+v", got, want)
	}
	if got := NewChecker(&CheckerConfig{StartedAt: started}).SysInfo(started).Commit; got != "unknown" {
		t.Fatalf("commit without a release build = %q, want unknown", got)
	}
}
