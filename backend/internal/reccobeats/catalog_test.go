package reccobeats

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const mbid = "007cefd7-58f5-434a-b772-6e8365f37cd7"
const row = `{"mbid":"` + mbid + `","title":"Something Comforting","artist":"Porter Robinson","durationMs":281933,"features":[{"tempo":144,"energy":0.5,"valence":0,"danceability":1,"acousticness":0.2,"instrumentalness":0,"mode":0}]}`

func TestOfflineCatalog(t *testing.T) {
	path := filepath.Join(t.TempDir(), "catalog.json")
	if err := os.WriteFile(path, []byte("["+row+"]"), 0600); err != nil {
		t.Fatal(err)
	}
	c, err := Load(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	p, ok := c.Lookup(mbid, "Ｓomething   COMFORTING", " Porter Robinson ", 283933)
	if !ok || p != (Profile{144, .5, 0, 1, .2, 0, "minor"}) {
		t.Fatalf("profile %+v, %t", p, ok)
	}
	for _, tc := range []struct {
		c                 *Catalog
		id, title, artist string
		ms                int
	}{
		{nil, mbid, "Something Comforting", "Porter Robinson", 281933},
		{c, strings.ToUpper(mbid), "Something Comforting", "Porter Robinson", 281933},
		{c, mbid, "Something Comforting (Live)", "Porter Robinson", 281933},
		{c, mbid, "Something Comforting", "Robinson", 281933},
		{c, mbid, "Something Comforting", "Porter Robinson", 279932},
		{c, mbid, "Something Comforting", "Porter Robinson", 0},
	} {
		if _, ok := tc.c.Lookup(tc.id, tc.title, tc.artist, tc.ms); ok {
			t.Errorf("unexpected hit %+v", tc)
		}
	}
}

func TestReleaseConsensus(t *testing.T) {
	const one = `{"tempo":143.987,"energy":0.56,"valence":0.29,"danceability":0.47,"acousticness":0.0449,"instrumentalness":0.00000383,"mode":1}`
	const two = `{"tempo":143.992,"energy":0.558,"valence":0.291,"danceability":0.474,"acousticness":0.0448,"instrumentalness":0.00000379,"mode":0}`
	path := filepath.Join(t.TempDir(), "catalog.json")
	load := func(features string) (*Catalog, error) {
		data := strings.Split(row, `"features":[`)[0] + `"features":[` + features + `]} `
		if err := os.WriteFile(path, []byte("["+data+"]"), 0600); err != nil {
			t.Fatal(err)
		}
		return Load(path)
	}
	for _, f := range []string{one + "," + two, two + "," + one + "," + two} {
		c, err := load(f)
		if err != nil {
			t.Fatal(err)
		}
		p, ok := c.Lookup(mbid, "Something Comforting", "Porter Robinson", 281933)
		if !ok || p.BPM != (143.987+143.992)/2.0 || p.Mode != "" || p.Energy != .559 {
			t.Fatalf("consensus %+v", p)
		}
	}
	for _, f := range []string{
		"",
		one + "," + strings.Replace(two, "143.992", "72", 1),
		one + "," + strings.Replace(two, "0.291", "0.8", 1),
		strings.Replace(one, "0.56", "null", 1),
		strings.Replace(one, "0.56", "1.1", 1),
		strings.Replace(one, "143.987", "0", 1),
	} {
		if c, err := load(f); err == nil || c != nil {
			t.Errorf("accepted %s", f)
		}
	}
}

func TestLoadRejectsInvalidSnapshot(t *testing.T) {
	path := filepath.Join(t.TempDir(), "catalog.json")
	for _, body := range []string{
		`[]`, `null`, "[" + row + "," + row + "]", "[" + row + "] {}",
		"[" + strings.Replace(row, mbid, strings.ToUpper(mbid), 1) + "]",
		"[" + strings.Replace(row, "Porter Robinson", " ", 1) + "]",
		"[" + row + "]" + strings.Repeat(" ", 1<<20),
	} {
		if err := os.WriteFile(path, []byte(body), 0600); err != nil {
			t.Fatal(err)
		}
		if c, err := Load(path); err == nil || c != nil {
			t.Error("invalid snapshot accepted")
		}
	}
}
