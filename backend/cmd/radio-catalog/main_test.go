package main

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/openmusicplayer/backend/internal/musicbrainz"
	"github.com/openmusicplayer/backend/internal/reccobeats"
)

const mbid = "007cefd7-58f5-434a-b772-6e8365f37cd7"
const input = `[{"mbid":"` + mbid + `","title":"Something Comforting","artist":"Porter Robinson","durationMs":281933}]`
const recording = `{"id":"` + mbid + `","isrcs":["USQE92000002","DEBW20900223"]}`
const track = `{"id":"97f61f13-365c-433c-a504-47268158c955","trackTitle":"Something Comforting","artists":[{"name":"Porter Robinson"}],"durationMs":281716,"isrc":"USQE92000002"}`
const feature = `{"id":"97f61f13-365c-433c-a504-47268158c955","isrc":"USQE92000002","tempo":144,"energy":0.56,"valence":0.29,"acousticness":0.0449,"instrumentalness":0,"danceability":0.47,"key":0,"mode":0}`

// Route the real provider clients through one loopback listener without
// exposing a URL override on the command line.
type localTransport struct{ target *url.URL }

func (l localTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	r := req.Clone(req.Context())
	r.URL.Scheme = l.target.Scheme
	r.URL.Host = l.target.Host
	return http.DefaultTransport.RoundTrip(r)
}

func TestPublicListWire(t *testing.T) {
	dir := t.TempDir()
	in, out := filepath.Join(dir, "public.json"), filepath.Join(dir, "catalog.json")
	if err := os.WriteFile(in, []byte(input), 0600); err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	var calls []string
	var times []time.Time
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		calls = append(calls, r.Method+" "+r.Host+r.RequestURI)
		times = append(times, time.Now())
		if r.Header.Get("Authorization") != "" || r.Header.Get("Cookie") != "" {
			t.Error("unexpected credentials")
		}
		switch r.URL.Path {
		case "/ws/2/recording/" + mbid:
			fmt.Fprint(w, recording)
		case "/v1/track":
			fmt.Fprintf(w, `{"content":[%s,%s]}`, strings.ReplaceAll(strings.Replace(track, "Something Comforting", "Other", 1), "97f61f13", "17f61f13"), track)
		case "/v1/audio-features":
			fmt.Fprintf(w, `{"content":[%s,%s]}`, feature, strings.Replace(strings.Replace(feature, "97f61f13", "17f61f13", 1), "144", "78", 1))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()
	target, _ := url.Parse(srv.URL)
	rt := localTransport{target}
	n, err := run(context.Background(), in, out, musicbrainz.NewClientWithTransport(nil, rt), rt)
	if err != nil || n != 1 {
		t.Fatalf("published %d, %v", n, err)
	}
	mu.Lock()
	defer mu.Unlock()
	const ids = "?ids=USQE92000002,DEBW20900223"
	want := []string{
		"GET musicbrainz.org/ws/2/recording/" + mbid + "?fmt=json&inc=isrcs",
		"GET api.reccobeats.com/v1/track" + ids,
		"GET api.reccobeats.com/v1/audio-features" + ids,
	}
	if !slices.Equal(calls, want) || times[2].Sub(times[1]) < time.Second {
		t.Fatalf("requests %v at %v", calls, times)
	}
	c, err := reccobeats.Load(out)
	if err != nil {
		t.Fatal(err)
	}
	p, ok := c.Lookup(mbid, "Something Comforting", "Porter Robinson", 281933)
	if !ok || p.Mode != "minor" || p.BPM != 144 || p.Energy != .56 {
		t.Fatalf("got %+v", p)
	}
}

func TestRefusalPreservesSnapshot(t *testing.T) {
	for _, tc := range []struct {
		name, body string
		calls      int
	}{
		{"bad input", strings.Replace(input, `"durationMs":281933`, `"durationMs":-1`, 1), 0},
		{"unreviewed fields", strings.Replace(input, `"title":`, `"url":"x","title":`, 1), 0},
		{"duplicate mbid", input[:len(input)-1] + "," + input[1:], 0},
		{"invalid artist", input, 2},
		{"redirect", input, 2},
		{"oversized", input, 2},
		{"crossed ISRC", input, 3},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			in, out := filepath.Join(dir, "in"), filepath.Join(dir, "out")
			if err := os.WriteFile(in, []byte(tc.body), 0600); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(out, []byte("previous"), 0600); err != nil {
				t.Fatal(err)
			}
			var count atomic.Int32
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				count.Add(1)
				switch r.URL.Path {
				case "/ws/2/recording/" + mbid:
					fmt.Fprint(w, recording)
				case "/v1/track":
					switch tc.name {
					case "invalid artist":
						fmt.Fprintf(w, `{"content":[%s]}`, strings.Replace(track, "Porter Robinson", " ", 1))
					case "redirect":
						http.Redirect(w, r, "/refused", http.StatusFound)
					case "oversized":
						fmt.Fprintf(w, `{"content":[%s]}`, track)
						fmt.Fprint(w, strings.Repeat(" ", 512<<10))
					default:
						fmt.Fprintf(w, `{"content":[%s]}`, track)
					}
				case "/v1/audio-features":
					fmt.Fprintf(w, `{"content":[%s]}`, strings.Replace(feature, "USQE92000002", "DEBW20900223", 1))
				default:
					t.Error("followed redirect")
				}
			}))
			defer srv.Close()
			target, _ := url.Parse(srv.URL)
			rt := localTransport{target}
			n, err := run(context.Background(), in, out, musicbrainz.NewClientWithTransport(nil, rt), rt)
			got, readErr := os.ReadFile(out)
			if err == nil || n != 0 || readErr != nil || string(got) != "previous" || int(count.Load()) != tc.calls {
				t.Fatalf("published %d, err=%v, read=%v, file=%q, calls=%d", n, err, readErr, got, count.Load())
			}
		})
	}
}
