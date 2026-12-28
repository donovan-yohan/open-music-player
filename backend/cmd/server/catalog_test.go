package main

import (
	"testing"
	"time"
)

func TestCatalogReleaseClock(t *testing.T) {
	for _, name := range []string{"", "UTC"} {
		if z, err := catalogLocation(name); err != nil || z != time.UTC {
			t.Fatal("unspecified zone must be UTC")
		}
	}
	zone, err := catalogLocation("America/Toronto")
	if err != nil {
		t.Fatal(err)
	}
	for _, date := range []time.Time{
		time.Date(2025, 1, 1, 5, 0, 0, 0, time.UTC),
		time.Date(2025, 7, 1, 4, 0, 0, 0, time.UTC),
	} {
		if date.Add(-time.Second).In(zone).Day() == 1 || date.In(zone).Day() != 1 {
			t.Fatal("release day changed at wrong midnight")
		}
	}
	for _, bad := range []string{"Local", "Bad/Timezone", " UTC"} {
		if _, err := catalogLocation(bad); err == nil {
			t.Fatal("accepted ambiguous timezone")
		}
	}
}
