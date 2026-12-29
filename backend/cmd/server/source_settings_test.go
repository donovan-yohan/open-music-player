package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/google/uuid"
)

func TestSourceSettingsAreExplicitScopedAndIndependent(t *testing.T) {
	if c, users, err := catalogPeers(func(k string) string {
		if k != "SOUNDQ_SLSKD_ENABLED" {
			t.Fatal("read unused setting")
		}
		return ""
	}); c != nil || len(users) != 0 || err != nil {
		t.Fatal("peers enabled by default")
	}
	account := uuid.New()
	values := map[string]string{"SOUNDQ_SLSKD_ENABLED": "1", "SOUNDQ_SLSKD_URL": "https://service.invalid", "PROWLARR_ENABLED": "true", "PROWLARR_URL": "https://offers.invalid", "PROWLARR_INDEXER_IDS": "9"}
	read := func(k string) string { return values[k] }
	key := uuid.NewString()
	folder := t.TempDir()
	file := filepath.Join(folder, "private-key")
	if err := os.WriteFile(file, []byte(key+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	values["SOUNDQ_SLSKD_API_KEY_FILE"] = file
	values["PROWLARR_API_KEY_FILE"] = file
	for _, bad := range []string{"", "*", "not-an-account", uuid.Nil.String(), account.String() + "," + account.String(), account.String() + ",", strings.Repeat("x", 4097)} {
		values["SOUNDQ_SLSKD_ACCOUNT_IDS"] = bad
		if c, users, err := catalogPeers(read); err == nil || c != nil || len(users) != 0 || strings.Contains(err.Error(), key) {
			t.Fatal("unsafe or unscoped configuration")
		}
	}
	values["SOUNDQ_SLSKD_ACCOUNT_IDS"] = account.String() + ", " + uuid.NewString()
	if c, users, err := catalogPeers(read); err != nil || c == nil || !users[account] || len(users) != 2 {
		t.Fatal("valid mounted credential declined", err)
	}
	if offers, err := catalogOffers(read); err != nil || offers == nil {
		t.Fatal("offers not configured")
	}
	values["SOUNDQ_SLSKD_API_KEY"] = key
	if c, _, err := catalogPeers(read); err == nil || c != nil {
		t.Fatal("ambiguous credential")
	}
	if offers, err := catalogOffers(read); err != nil || offers == nil {
		t.Fatal("independent service lost")
	}
	delete(values, "SOUNDQ_SLSKD_API_KEY_FILE")
	if c, _, err := catalogPeers(read); err != nil || c == nil {
		t.Fatal("inline key rejected")
	}
	link := filepath.Join(folder, "symlink")
	if err := os.Symlink(file, link); err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{"relative", folder, link, file + ".absent"} {
		values["PROWLARR_API_KEY_FILE"] = bad
		if c, err := catalogOffers(read); err == nil || c != nil || strings.Contains(err.Error(), folder) || strings.Contains(err.Error(), key) {
			t.Fatal("unsafe key path or disclosure")
		}
	}
	values["PROWLARR_API_KEY_FILE"] = file
	for _, data := range []string{"", key + "\nother", strings.Repeat("x", 1024)} {
		if err := os.WriteFile(file, []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
		if c, err := catalogOffers(read); err == nil || c != nil {
			t.Fatal("accepted invalid key file")
		}
	}
}
