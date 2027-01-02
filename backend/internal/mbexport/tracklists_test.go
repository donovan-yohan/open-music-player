package mbexport

import (
	"bytes"
	"errors"
	"strings"
	"testing"
)

func TestTracklists(t *testing.T) {
	ctx, db := replica(t)
	execute(t, ctx, db, readSQL(t, "testdata/tracklists.sql"))
	var out bytes.Buffer
	stats, err := ExportTracklists(ctx, db, &out)
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSuffix(out.String(), "\n"), "\n")
	group, edition, track := "20000000-0000-4000-8000-00000000000", "40000000-0000-4000-8000-0000000000", "50000000-0000-4000-8000-0000000000"
	birch := `{"name":"Birch","artist":{"id":"10000000-0000-4000-8000-000000000002","name":"Birch"}}`
	both := `[{"name":"Á.","joinphrase":" + ","artist":{"id":"` + artistID + `","name":"Áster"}},` + birch + `]`
	song := func(n string) string { return `"recording":{"id":"30000000-0000-4000-8000-00000000000` + n + `"}}` }
	want := []string{
		`{"format":"soundq-tracklists-v1","schema":31,"kind":"snapshot","from":0,"sequence":40,"asOf":"2024-05-20T08:00:00Z"}`,
		// The group's date is its first edition's. Editions follow the date,
		// then the country in byte order, then the barcode, unknown last.
		`{"group":{"id":"` + group + `1","title":"Spring","primary-type":"EP","first-release-date":"2022-02-28","artist-credit":` + both + `,"releases":[` +
			`{"id":"` + edition + `10","title":"Spring","date":"2022-02-28","country":"AX","status":"Official","media":[{"position":1,"format":"Digital Media","track-count":2},{"position":2,"format":"CD","track-count":1}]},` +
			`{"id":"` + edition + `15","title":"Spring","date":"2022-02-28","country":"XW","status":"Bootleg","media":[]},` +
			`{"id":"` + edition + `14","title":"Spring","date":"2022-02-28","country":"XW","status":"Official","media":[]},` +
			`{"id":"` + edition + `11","title":"Spring deluxe","artist-credit":[` + birch + `],"date":"2023","country":"AT","status":"Official","disambiguation":"deluxe","media":[{"position":1,"track-count":1}]}]}}`,
		`{"release":{"id":"` + edition + `10","release-group":"` + group + `1","media":[{"tracks":[` +
			`{"id":"` + track + `20","position":1,"number":"1","title":"Bloom","length":200123,` + song("1") + `,` +
			`{"id":"` + track + `21","position":2,"number":"2","title":"Bloom (reprise)","artist-credit":[` + birch + `],` + song("1") + `]},` +
			`{"pregap":{"id":"` + track + `22","position":0,"number":"0","title":"Standalone","length":5000,` + song("3") + `,` +
			`"tracks":[{"id":"` + track + `23","position":1,"number":"A1","title":"Bloom (live)","length":201000,` + song("2") + `],` +
			`"data-tracks":[{"id":"` + track + `24","position":2,"number":"2","title":"Film","length":90000,` + song("4") + `]}]}}`,
		`{"release":{"id":"` + edition + `15","release-group":"` + group + `1","media":[]}}`,
		`{"release":{"id":"` + edition + `14","release-group":"` + group + `1","media":[]}}`,
		`{"release":{"id":"` + edition + `11","release-group":"` + group + `1","media":[{"tracks":[{"id":"` + track + `02","position":1,"number":"2","title":"Bloom (alt title)","artist-credit":` + both + `,` + song("1") + `]}]}}`,
		// A cancelled edition is listed but doesn't date the group.
		`{"group":{"id":"` + group + `2","title":"Seasons","first-release-date":"2027-09","artist-credit":` + both + `,"releases":[` +
			`{"id":"` + edition + `13","title":"Cancelled","date":"1990-12-05","country":"AT","status":"Cancelled","media":[{"position":1,"track-count":0}]},` +
			`{"id":"` + edition + `12","title":"Seasons","date":"2027-09","status":"Official","media":[{"position":1,"track-count":2}]}]}}`,
		`{"release":{"id":"` + edition + `13","release-group":"` + group + `2","media":[{}]}}`,
		`{"release":{"id":"` + edition + `12","release-group":"` + group + `2","media":[{"tracks":[` +
			`{"id":"` + track + `03","position":1,"number":"3","title":"Bloom",` + song("1") + `,{"id":"` + track + `04","position":2,"number":"4","title":"Bloom (live)",` + song("2") + `]}]}}`,
		`{"group":{"id":"` + group + `3","title":"[untitled]","artist-credit":[` + birch + `],"releases":[]}}`,
		`{"merged":["` + group + `a","` + group + `1"]}`,
		`{"merged":["` + edition + `0a","` + edition + `10"]}`,
	}
	for i, line := range want {
		if i >= len(lines) || lines[i] != line {
			t.Fatalf("line %d:\n%s\nwant\n%s", i, strings.Join(lines[i:min(i+1, len(lines))], ""), line)
		}
	}
	if len(lines) != len(want)+1 || !strings.Contains(lines[len(want)], `"end":true,"count":11`) || stats.Count != 11 || stats.Sequence != 40 {
		t.Fatalf("%+v, ends with %s", stats, lines[len(lines)-1])
	}

	execute(t, ctx, db, `DELETE FROM musicbrainz.artist_credit_name WHERE artist_credit=2`)
	out.Reset()
	var broken *ProjectionError
	if _, err := ExportTracklists(ctx, db, &out); !errors.As(err, &broken) || broken.Kind != "track" || strings.Contains(out.String(), `"end"`) {
		t.Fatalf("a credit with no artists: %v", err)
	}
}

func TestPartialDates(t *testing.T) {
	n := func(v int) *int { return &v }
	for want, d := range map[string]partial{
		"": {}, "2024": {n(2024)}, "2024-02": {n(2024), n(2)}, "2024-02-29": {n(2024), n(2), n(29)}, "0987": {n(987)},
		"2024-??-03": {n(2024), nil, n(3)}, "????-05": {nil, n(5)}, "????-??-07": {nil, nil, n(7)},
	} {
		if got := d.String(); got != want {
			t.Errorf("%q, want %q", got, want)
		}
	}
	if (partial{n(2024)}).compare(partial{n(2024), n(12)}) <= 0 || (partial{}).compare(partial{n(2030)}) <= 0 || (partial{n(1)}).compare(partial{n(1)}) != 0 {
		t.Error("an unknown part must come last")
	}
}
