package lyrics

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const exampleRecording = "c3f26458-2987-44dc-9b8d-a1d1c25f5d3b"
const exampleISRC = "JPZZZ2600123"

func fixture(t *testing.T, handler http.HandlerFunc, isrcs func(context.Context, string) ([]string, error)) *Resolver {
	t.Helper()
	s := httptest.NewTLSServer(handler)
	t.Cleanup(s.Close)
	r := New("SoundQ-Test/1.0 (https://example.com)", isrcs)
	r.lrURL, r.amllURL = s.URL+"/api/search", s.URL+"/v1/lyrics/get"
	r.http.Transport = s.Client().Transport
	return r
}

func TestResolveNativeTitleFallbackAfterExactAMLLMiss(t *testing.T) {
	var calls atomic.Int32
	const nativeYAML = `version: '1.0'
metadata: {title: 新宝島, artist: サカナクション, album: 新宝島, duration_ms: 306120}
lines:
  - text: '月影 です'
    start_ms: 1200
    end_ms: 3000
    words:
      - {text: '月', start_ms: 1200, end_ms: 1400}
      - {text: '影 ', start_ms: 1500, end_ms: 2300}
      - {text: 'です', start_ms: 2300, end_ms: 2900}
`
	r := fixture(t, func(w http.ResponseWriter, req *http.Request) {
		if req.UserAgent() != "SoundQ-Test/1.0 (https://example.com)" {
			t.Error("application user agent not forwarded")
		}
		q := req.URL.Query()
		switch n := calls.Add(1); n {
		case 1:
			if req.URL.Path != "/v1/lyrics/get" || len(q) != 1 || q.Get("isrc") != "JPVI01527970" {
				t.Error("AMLL did not get the exact, isolated ISRC lookup")
			}
			w.WriteHeader(404)
		case 2:
			if req.URL.Path != "/api/search" || len(q) != 3 || q.Get("track_name") != "新宝島" || q.Get("artist_name") != "サカナクション" || q.Get("album_name") != "新宝島" {
				t.Error("LRCLIB did not get the scoped native title/release query")
			}
			_ = json.NewEncoder(w).Encode([]map[string]any{
				lrFixture(3911906, "新宝島", "サカナクション", "834.194", 305, false, "[00:01.00]Wrong", ""),
				lrFixture(2861757, "新宝島", "サカナクション", "新宝島", 302, false, "[00:01.00]Wrong", ""),
				lrFixture(12507732, "新宝島", "サカナクション", "新宝島", 306.1199872, false, "", nativeYAML),
			})
		default:
			t.Errorf("unexpected lookup %d", n)
			w.WriteHeader(500)
		}
	}, func(_ context.Context, id string) ([]string, error) {
		if id != "2105d90d-c6c1-4828-b302-4ec094fd0621" {
			t.Error("wrong MusicBrainz recording ID")
		}
		return []string{"JPVI01527970"}, nil
	})
	got, err := r.Resolve(context.Background(), Request{Title: "新宝島", Artist: "サカナクション", Album: "新宝島", DurationMS: 305000, RecordingID: "2105d90d-c6c1-4828-b302-4ec094fd0621", Verified: true})
	if err != nil || got.Provider != "lrclib" || got.ProviderID != "12507732" || got.Match != "metadata" || got.Timing != "word" || len(got.Lines) != 1 || len(got.Lines[0].Words) != 3 || got.Lines[0].Words[1].Text != "影 " || calls.Load() != 2 {
		t.Fatalf("unexpected candidate = %#v, error = %v, requests = %d", got, err, calls.Load())
	}
}

func TestResolveRejectsAmbiguityAndWrongCut(t *testing.T) {
	req := Request{Title: "Tｅst 月", Artist: "作者", Album: "源", DurationMS: 10000}
	single := lrFixture(1, "Test 月", "作者", "源", 10, false, "[00:01.01]first", "")
	for _, tc := range []struct {
		name   string
		change func(*Request)
		rows   []map[string]any
		want   error
		calls  int32
	}{
		{"nfkc", nil, []map[string]any{single}, nil, 1},
		{"ambiguous", nil, []map[string]any{single, lrFixture(2, "Test 月", "作者", "源", 10.1, false, "", "")}, ErrNotFound, 1},
		{"wrong album", nil, []map[string]any{lrFixture(1, "Test 月", "作者", "別", 10, false, "[00:01.01]wrong", "")}, ErrNotFound, 1},
		{"wrong duration", nil, []map[string]any{lrFixture(1, "Test 月", "作者", "源", 12.01, false, "[00:01.01]wrong", "")}, ErrNotFound, 1},
		{"live never drops tag", func(r *Request) { r.Title += " (Live at Arena)" }, []map[string]any{single}, ErrNotFound, 1},
		{"known unresolved version", func(r *Request) { r.Version = "radio edit" }, []map[string]any{single}, ErrNotFound, 0},
		{"instrumental never receives vocal", func(r *Request) { r.Title += "（Instrumental）" }, []map[string]any{lrFixture(1, "Test 月 (Instrumental)", "作者", "源", 10, false, "[00:01.01]wrong", "")}, ErrNotFound, 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var n atomic.Int32
			r := fixture(t, func(w http.ResponseWriter, _ *http.Request) { n.Add(1); _ = json.NewEncoder(w).Encode(tc.rows) }, nil)
			input := req
			if tc.change != nil {
				tc.change(&input)
			}
			got, err := r.Resolve(context.Background(), input)
			if !errors.Is(err, tc.want) || n.Load() != tc.calls || (err != nil && !reflect.DeepEqual(got, Track{})) || (err == nil && (got.Timing != "line" || len(got.Lines) != 1 || got.Lines[0].StartMS != 1010)) {
				t.Fatalf("track = %#v, error = %v, calls = %d", got, err, n.Load())
			}
		})
	}
}

func TestResolveInstrumentalClassificationRequiresVersionEvidence(t *testing.T) {
	for _, tc := range []struct {
		name, title, version string
		amllCalls, lrCalls   int32
		provider             string
	}{
		{"literal-title-amll", "Karaoke", "", 1, 0, "amll"},
		{"literal-group-title-amll", "(Karaoke)", "", 1, 0, "amll"},
		{"title-word-lrclib", "Karaoke Stories", "", 1, 1, "lrclib"},
		{"title-before-dash-lrclib", "Karaoke – Stories", "", 1, 1, "lrclib"},
		{"parenthesized-version", "Song (Karaoke)", "", 0, 1, ""},
		{"bracketed-version", "Song [Off-vocal]", "", 0, 1, ""},
		{"stacked-version", "Song (Karaoke) [Remaster]", "", 0, 1, ""},
		{"dash-version", "Song - Instrumental", "", 0, 1, ""},
		{"en-dash-version", "Song – Instrumental", "", 0, 1, ""},
		{"em-dash-with-group", "Song — Instrumental [Remastered]", "", 0, 1, ""},
		{"nested-version", "Song (Karaoke (Remastered))", "", 0, 1, ""},
		{"mixed-nested-version", "Song [Off-vocal [Remastered (2026)]]", "", 0, 1, ""},
		{"explicit-version", "Song", "Karaoke", 0, 0, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var lookups, amll, lr atomic.Int32
			r := fixture(t, func(w http.ResponseWriter, req *http.Request) {
				q := req.URL.Query()
				switch req.URL.Path {
				case "/v1/lyrics/get":
					amll.Add(1)
					if len(q) != 1 || len(q["isrc"]) != 1 || q.Get("isrc") != exampleISRC {
						t.Error("AMLL did not receive only the verified ISRC")
					}
					if tc.provider != "amll" {
						w.WriteHeader(http.StatusNotFound)
						return
					}
					_ = json.NewEncoder(w).Encode(map[string]any{"status": 200, "data": map[string]any{"id": 7, "format": "ttml", "isrcs": []string{exampleISRC}, "musicNames": []string{tc.title}, "artistNames": []string{"Artist"}, "albumNames": []string{"Album"}, "lyrics": sampleTTML}})
				case "/api/search":
					lr.Add(1)
					if len(q) != 3 || q.Get("track_name") != tc.title || q.Get("artist_name") != "Artist" || q.Get("album_name") != "Album" {
						t.Error("LRCLIB did not receive only the unchanged source signature")
					}
					_ = json.NewEncoder(w).Encode([]map[string]any{lrFixture(9, tc.title, "Artist", "Album", 10, false, "[00:01]fixture", "")})
				default:
					t.Error("unexpected lookup route")
					w.WriteHeader(http.StatusInternalServerError)
				}
			}, func(_ context.Context, recording string) ([]string, error) {
				lookups.Add(1)
				if recording != exampleRecording {
					t.Error("unexpected recording lookup")
				}
				return []string{exampleISRC}, nil
			})
			got, err := r.Resolve(context.Background(), Request{Title: tc.title, Version: tc.version, Artist: "Artist", Album: "Album", DurationMS: 10000, RecordingID: exampleRecording, Verified: true})
			if tc.provider == "" {
				if !errors.Is(err, ErrNotFound) || !reflect.DeepEqual(got, Track{}) {
					t.Errorf("instrumental request got %#v, error %v; want not found", got, err)
				}
			} else if err != nil || got.Provider != tc.provider || got.Instrumental || len(got.Lines) != 1 {
				t.Errorf("vocal request got %#v, error %v; want %s lyrics", got, err, tc.provider)
			}
			if lookups.Load() != tc.amllCalls || amll.Load() != tc.amllCalls || lr.Load() != tc.lrCalls {
				t.Errorf("recording lookups = %d, AMLL = %d, LRCLIB = %d; want %d, %d, %d", lookups.Load(), amll.Load(), lr.Load(), tc.amllCalls, tc.amllCalls, tc.lrCalls)
			}
		})
	}
}

func TestResolveAMLLRequiresReturnedISRCMetadataAndExplicitDuration(t *testing.T) {
	for _, tc := range []struct {
		name, isrc, album, document string
		want                        error
	}{
		{"exact match", exampleISRC, "月影", sampleTTML, nil},
		{"foreign ISRC", "JPZZZ2600124", "月影", sampleTTML, ErrNotFound},
		{"foreign release", exampleISRC, "別", sampleTTML, ErrNotFound},
		{"missing duration", exampleISRC, "月影", strings.Replace(sampleTTML, ` dur="00:10.000"`, "", 1), ErrNotFound},
		{"mismatched duration", exampleISRC, "月影", strings.Replace(sampleTTML, `00:10.000`, `00:13.000`, 1), ErrNotFound},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var amll, lr atomic.Int32
			r := fixture(t, func(w http.ResponseWriter, req *http.Request) {
				switch req.URL.Path {
				case "/v1/lyrics/get":
					amll.Add(1)
					_ = json.NewEncoder(w).Encode(map[string]any{"status": 200, "data": map[string]any{"id": 232323, "format": "ttml", "isrcs": []string{tc.isrc}, "musicNames": []string{"月影"}, "artistNames": []string{"原作者"}, "albumNames": []string{tc.album}, "lyrics": tc.document}})
				case "/api/search":
					lr.Add(1)
					fmt.Fprint(w, "[]")
				default:
					t.Error("unexpected fuzzy or detail dispatch")
					w.WriteHeader(500)
				}
			}, func(context.Context, string) ([]string, error) { return []string{exampleISRC, exampleISRC}, nil })
			got, err := r.Resolve(context.Background(), Request{Title: "月影", Artist: "原作者", Album: "月影", DurationMS: 10000, RecordingID: exampleRecording, Verified: true})
			if !errors.Is(err, tc.want) || amll.Load() != 1 || (err == nil && (lr.Load() != 0 || got.Match != "isrc" || got.ProviderID != "232323" || got.Timing != "word")) || (err != nil && (lr.Load() != 1 || !reflect.DeepEqual(got, Track{}))) {
				t.Fatalf("track = %#v, error = %v, amll = %d, lr = %d", got, err, amll.Load(), lr.Load())
			}
		})
	}
}

func TestResolveRefusesRedirectAndOversizedOrStalledProvider(t *testing.T) {
	for _, tc := range []struct {
		name    string
		handler http.HandlerFunc
	}{
		{"redirect", func(w http.ResponseWriter, req *http.Request) { http.Redirect(w, req, "/never?private=synthetic", 302) }},
		{"oversized", func(w http.ResponseWriter, _ *http.Request) {
			fmt.Fprint(w, "[]"+strings.Repeat(" ", maxResponseBytes))
		}},
		{"stall", func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(200)
			w.(http.Flusher).Flush()
			<-r.Context().Done()
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var n atomic.Int32
			r := fixture(t, func(w http.ResponseWriter, req *http.Request) {
				if n.Add(1) != 1 {
					t.Error("extra dispatch")
				}
				tc.handler(w, req)
			}, nil)
			r.http.Timeout = 200 * time.Millisecond
			got, err := r.Resolve(context.Background(), Request{Title: "月影", Artist: "原作者", Album: "月影", DurationMS: 10000})
			if n.Load() != 1 || !errors.Is(err, ErrUnavailable) || !reflect.DeepEqual(got, Track{}) || strings.Contains(err.Error(), "synthetic") {
				t.Fatalf("track = %#v, error = %v, dispatches = %d", got, err, n.Load())
			}
		})
	}
}

func lrFixture(id int, title, artist, album string, duration float64, instrumental bool, lrc, yaml string) map[string]any {
	return map[string]any{"id": id, "trackName": title, "artistName": artist, "albumName": album, "duration": duration, "instrumental": instrumental, "syncedLyrics": lrc, "lyricsfile": yaml}
}
