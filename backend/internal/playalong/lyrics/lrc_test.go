package lyrics

import (
	"reflect"
	"testing"
)

func TestLRCLineBoundaries(t *testing.T) {
	lines, err := parseLRC("\ufeff[ar:Example]\r\n[offset:+100]\n[00:02.30][00:06.400]月 影\n[00:04.20]\n[00:08]おわり", 10000)
	want := []Line{{StartMS: 2200, EndMS: 4100, Text: "月 影"}, {StartMS: 6300, EndMS: 7900, Text: "月 影"}, {StartMS: 7900, EndMS: 10000, Text: "おわり"}}
	if err != nil || !reflect.DeepEqual(lines, want) {
		t.Fatalf("lines = %#v, error = %v; want %#v", lines, err, want)
	}
}

func TestLRCUsesOnlyInRangeBlankMarkersForLineEnds(t *testing.T) {
	lines, err := parseLRC("[00:01]first\n[00:02]\n[00:04]second\n[00:10.100]\n[00:10.200]   ", 10000)
	want := []Line{{StartMS: 1000, EndMS: 2000, Text: "first"}, {StartMS: 4000, EndMS: 10000, Text: "second"}}
	if err != nil || !reflect.DeepEqual(lines, want) {
		t.Fatalf("lines = %#v, error = %v; want %#v", lines, err, want)
	}
}

func TestLRCRejectsOutOfSourceAndMalformedTiming(t *testing.T) {
	for _, raw := range []string{"[00:02.01]valid\n[00:12.00]out", "[00:02.01]valid\n[00:61.01]bad", "[offset:1]\n[offset:2]\n[00:02.01]valid", "[00:00.001]before\n[offset:20]"} {
		if lines, err := parseLRC(raw, 10000); err == nil || lines != nil {
			t.Fatalf("invalid LRC returned lines = %#v, error = %v", lines, err)
		}
	}
}
