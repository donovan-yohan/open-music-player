package slskd

import (
	"strings"
	"testing"

	"github.com/openmusicplayer/backend/internal/catalog"
)

func song() catalog.Record {
	return catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: "01234567-1234-4567-8901-123456789abc", Artist: "Tést Band", Title: "One Song", DurationMS: 183400, Album: "First"}, SourceURLs: []string{"private"}}
}

func TestEligible(t *testing.T) {
	if !Eligible(song()) {
		t.Fatal("canonical song rejected")
	}
	for name, change := range map[string]func(*catalog.Record){
		"deleted":    func(s *catalog.Record) { s.Deleted = true },
		"album":      func(s *catalog.Record) { s.Kind = catalog.Album },
		"invalid":    func(s *catalog.Record) { s.MBID = "other" },
		"version":    func(s *catalog.Record) { s.Version = "live" },
		"unknown":    func(s *catalog.Record) { s.Artist = "[unknown artist]" },
		"missing":    func(s *catalog.Record) { s.Title = "..." },
		"url":        func(s *catalog.Record) { s.Artist = "https://example.invalid" },
		"control":    func(s *catalog.Record) { s.Title = "Line\nbreak" },
		"long":       func(s *catalog.Record) { s.Title = strings.Repeat("あ", 100) },
		"credential": func(s *catalog.Record) { s.Title = "ＡＰＩ key" },
	} {
		t.Run(name, func(t *testing.T) {
			s := song()
			change(&s)
			if Eligible(s) {
				t.Error("unsafe selection")
			}
		})
	}
}

func TestExactRecording(t *testing.T) {
	for _, name := range []string{`Music\Test Band\First\02 - ONE Song.FLAC`, "Test Band/One Song.flac", "#01 Test Band - One Song.flac", "Test Band - 01. One Song.flac", "Test Band - One Song.flac"} {
		got, partial := listings(song(), []response{{Files: []file{{Filename: name, Size: 1, Length: 182}}}})
		if partial || len(got) != 1 || got[0] != (Listing{Format: "flac", SizeBytes: 1, DurationMS: 182000}) {
			t.Errorf("missed %q", name)
		}
	}
	for _, name := range []string{"One Song.flac", "Other/One Song.flac", "Test Band/Other Artist/One Song.flac",
		"Live/Test Band/One Song.flac",
		"Test Band/Other - One Song.flac", "Test Band/Live/One Song.flac", "Test Band - One Song (Remix).flac", "Test Band - One Song 2.flac",
		"Another Test Band - One Song.flac", "Test Band - One Song.flac.exe", "Test Band - One Song"} {
		got, _ := listings(song(), []response{{Files: []file{{Filename: name, Size: 1}}}})
		if got == nil || len(got) != 0 {
			t.Errorf("accepted %q or nil result", name)
		}
	}
}

func TestBounds(t *testing.T) {
	s := song()
	s.DurationMS = 0
	f := file{Filename: "Test Band - One Song.flac", Extension: "FLAC", Size: 1 << 40, Length: 86400, BitRate: 20000, BitDepth: 64, SampleRate: 768000}
	got, partial := listings(s, []response{{Files: []file{f, f}}})
	if partial || len(got) != 1 || got[0] != (Listing{"flac", 1 << 40, 86400000, 20000, 64, 768000}) {
		t.Fatal(got, partial)
	}
	for i, mutate := range []func(*file){
		func(f *file) { f.Size++ },
		func(f *file) { f.Size = 0 },
		func(f *file) { f.IsLocked = true },
		func(f *file) { f.Extension = "wav" },
		func(f *file) { f.Length++ },
		func(f *file) { f.Length = -1 },
		func(f *file) { f.BitRate++ },
		func(f *file) { f.BitDepth++ },
		func(f *file) { f.SampleRate++ },
	} {
		bad := f
		mutate(&bad)
		if got, _ := listings(s, []response{{Files: []file{bad}}}); len(got) != 0 {
			t.Errorf("accepted variant %d", i)
		}
	}
	if got, _ := listings(song(), []response{{Files: []file{f}}}); len(got) != 0 {
		t.Error("accepted conflicting duration")
	}
	var files []file
	for i := 1; i <= 25; i++ {
		f.Size = int64(i)
		files = append(files, f)
	}
	got, partial = listings(s, []response{{Files: files}})
	if len(got) != 24 || !partial {
		t.Fatal(len(got), partial)
	}
	for _, ext := range []string{"flac", "mp3", "opus", "ogg", "wav", "m4a", "aac", "alac", "aiff"} {
		got, partial = listings(s, []response{{Files: []file{{Filename: "Test Band - One Song." + ext, Size: 1}}}})
		if partial || len(got) != 1 || got[0].Format != ext {
			t.Error(ext)
		}
	}
}
