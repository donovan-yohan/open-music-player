package slskd

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/http/httptrace"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
)

const key = "synthetic_test.key-123"

func env(enabled, base, key string) func(string) string {
	return func(name string) string {
		return map[string]string{"SOUNDQ_SLSKD_ENABLED": enabled, "SOUNDQ_SLSKD_URL": base, "SOUNDQ_SLSKD_API_KEY": key}[name]
	}
}

func TestConfiguration(t *testing.T) {
	for _, off := range []string{"", "0", "false"} {
		c, err := NewFromEnv(func(name string) string {
			if name != "SOUNDQ_SLSKD_ENABLED" {
				t.Fatal("read disabled settings")
			}
			return off
		})
		if c != nil || err != nil {
			t.Error("not disabled")
		}
	}
	for _, base := range []string{"https://host.invalid", "http://[::1]:5000", "http://127.0.0.1:5030/prefix/"} {
		c, err := NewFromEnv(env("true", base, key))
		if err != nil || c == nil {
			t.Fatal(err)
		}
		if strings.Contains(fmt.Sprintf("%v %+v %#v", c, c, c), key) || c.transport.Proxy != nil {
			t.Error("configuration exposure")
		}
	}
	reject := func(enabled, base, value string) {
		t.Helper()
		c, err := NewFromEnv(env(enabled, base, value))
		if c != nil || err == nil || strings.Contains(err.Error(), key) || strings.Contains(err.Error(), "private") {
			t.Error("accepted or exposed invalid settings")
		}
	}
	for _, base := range []string{"", "http://localhost", "http://127.0.0.2", "http://[::ffff:127.0.0.1]", "http://[127.0.0.1]",
		"https://user@host", "https://host:0", "https://host:65536", "https://host:", "https://host/#private", "https://host?private",
		"https://host//", "https://host/../private", "https://host/%2e", "https://host/" + key, "https://bad..host"} {
		reject("1", base, key)
	}
	for _, v := range []string{"", strings.Repeat("x", 15), strings.Repeat("x", 256), key + "\n", key + "+"} {
		reject("true", "https://host", v)
	}
	reject("yes", "https://host", key)
}

const endpoint = "/prefix/api/v0/searches"
const final = `"state":"Completed, TimedOut","isComplete":true,"endedAt":"2026-01-01T00:00:00Z"`

type daemon struct {
	mu      sync.Mutex
	id      string
	methods []string
	reply   func(http.ResponseWriter, *http.Request, string, int)
}

func (d *daemon) client(t *testing.T) *Client {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		d.mu.Lock()
		defer d.mu.Unlock()
		d.methods = append(d.methods, r.Method)
		if r.Header.Get("X-API-Key") != key {
			t.Error("missing credential")
		}
		want := endpoint
		if r.Method == "POST" {
			var body map[string]any
			if json.NewDecoder(r.Body).Decode(&body) != nil {
				t.Error("bad request")
				return
			}
			d.id, _ = body["id"].(string)
			id, err := uuid.Parse(d.id)
			if err != nil || id.Version() != 4 || len(body) != 5 || body["searchText"] != "Tést Band One Song" ||
				body["searchTimeout"] != float64(5000) || body["fileLimit"] != float64(200) || body["responseLimit"] != float64(50) {
				t.Error("unexpected search payload")
			}
		} else {
			want += "/" + d.id
			if r.Method == "GET" {
				want += "?includeResponses=true"
			}
		}
		if r.RequestURI != want {
			t.Error("request escaped owned endpoint")
		}
		d.reply(w, r, d.id, len(d.methods))
	}))
	t.Cleanup(srv.Close)
	c, err := NewFromEnv(env("1", srv.URL+"/prefix", key))
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func (d *daemon) check(t *testing.T, want string) {
	t.Helper()
	d.mu.Lock()
	defer d.mu.Unlock()
	if got := strings.Join(d.methods, " "); got != want {
		t.Errorf("got %s want %s", got, want)
	}
}

func status(w http.ResponseWriter, id, fields string) {
	fmt.Fprintf(w, `{"id":%q,"searchText":"Tést Band One Song",%s}`, id, fields)
}

func TestSearchWaitsForFinalizedFacts(t *testing.T) {
	d := daemon{reply: func(w http.ResponseWriter, r *http.Request, id string, n int) {
		switch n {
		case 1:
			status(w, id, `"state":"Requested"`)
		case 2:
			status(w, id, `"state":"Completed, TimedOut","isComplete":true,"responses":[]`)
		case 3:
			status(w, id, final+`,"responses":[{"username":"private","files":[
{"filename":"private/Test Band - One Song.MP3","size":7,"length":183,"bitRate":320},
{"filename":"Test Band - One Song.mp3","size":7,"length":183,"bitRate":320},
{"filename":"Test Band - One Song.wav","size":8,"isLocked":true}],
"lockedFiles":[{"filename":"Test Band - One Song.wav","size":9}]}]`)
		case 4:
			w.WriteHeader(204)
		default:
			t.Error("replay")
		}
	}}
	c := d.client(t)
	ctx := httptrace.WithClientTrace(t.Context(), &httptrace.ClientTrace{WroteHeaderField: func(string, []string) { t.Error("caller trace exposed") }})
	got, partial, err := c.Search(ctx, song())
	data, _ := json.Marshal(got)
	if partial || err != nil || string(data) != `[{"format":"mp3","sizeBytes":7,"durationMs":183000,"bitrateKbps":320}]` {
		t.Fatal(string(data), partial, err)
	}
	if _, _, err = c.Search(ctx, song()); err == nil {
		t.Error("no pacing")
	}
	d.check(t, "POST GET GET DELETE")
}

func TestCancellationAndAdmission(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	entered := make(chan struct{})
	d := daemon{reply: func(w http.ResponseWriter, r *http.Request, id string, n int) {
		switch r.Method {
		case "POST":
			status(w, id, `"state":"InProgress"`)
		case "GET":
			close(entered)
			<-r.Context().Done()
		case "DELETE":
			w.WriteHeader(204)
		}
	}}
	c := d.client(t)
	done := make(chan error, 1)
	go func() { _, _, err := c.Search(ctx, song()); done <- err }()
	select {
	case <-entered:
	case <-done:
		t.Fatal("search not started")
	}
	if _, _, err := c.Search(ctx, song()); err == nil {
		t.Error("overlap")
	}
	cancel()
	if err := <-done; err != context.Canceled {
		t.Error(err)
	}
	d.check(t, "POST GET PUT DELETE")
}

func TestBusySearchStopsOnceAndReadsOnlyFinalPartialResults(t *testing.T) {
	d := daemon{reply: func(w http.ResponseWriter, r *http.Request, id string, n int) {
		switch n {
		case 1, 2:
			status(w, id, `"state":"InProgress","responseCount":1`)
		case 3:
			w.WriteHeader(200)
		case 4:
			status(w, id, `"state":"Completed, `+canceledState+`","isComplete":true,"responses":[]`)
		case 5:
			status(w, id, strings.Replace(final, "TimedOut", canceledState, 1)+`,"responses":[{"files":[{"filename":"Test Band - One Song.mp3","size":7}]}]`)
		case 6:
			w.WriteHeader(204)
		default:
			t.Error("unbounded polling")
		}
	}}
	got, partial, err := d.client(t).search(t.Context(), song(), 0)
	if err != nil || !partial || len(got) != 1 || got[0].SizeBytes != 7 {
		t.Fatalf("lost finalized listing: %+v, %v, %v", got, partial, err)
	}
	d.check(t, "POST GET PUT GET GET DELETE")
}

func TestFailedEarlyStopStillCleansUp(t *testing.T) {
	d := daemon{reply: func(w http.ResponseWriter, r *http.Request, id string, n int) {
		switch n {
		case 1, 2:
			status(w, id, `"state":"InProgress","responseCount":1`)
		case 3:
			w.WriteHeader(http.StatusNotFound)
		case 4:
			w.WriteHeader(http.StatusOK)
		case 5:
			w.WriteHeader(http.StatusNoContent)
		}
	}}
	if got, partial, err := d.client(t).search(t.Context(), song(), 0); err == nil || !partial || len(got) != 0 {
		t.Fatal("accepted results after an unconfirmed stop")
	}
	d.check(t, "POST GET PUT PUT DELETE")
}

func TestSearchRefusals(t *testing.T) {
	for _, tc := range []struct{ name, want string }{
		{"bad creation ID", "POST PUT DELETE"},
		{"start failed", "POST PUT DELETE"},
		{"redirect", "POST PUT DELETE"},
		{"rate limited", "POST PUT DELETE"},
		{"bad status ID", "POST GET PUT DELETE"},
		{"wrong query", "POST GET PUT DELETE"},
		{"oversize", "POST GET PUT DELETE"},
		{"invalid JSON", "POST GET PUT DELETE"},
		{"Errored", "POST GET DELETE"},
		{canceledState, "POST GET DELETE"},
		{"missing responses", "POST GET DELETE"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			d := daemon{reply: func(w http.ResponseWriter, r *http.Request, id string, n int) {
				switch r.Method {
				case "POST":
					switch tc.name {
					case "bad creation ID":
						id = uuid.NewString()
					case "start failed":
						http.Error(w, key, 409)
						return
					case "redirect":
						w.Header().Set("Location", "/private/"+key)
						w.WriteHeader(307)
						return
					case "rate limited":
						http.Error(w, key, 429)
						return
					}
					status(w, id, `"state":"Requested"`)
				case "GET":
					switch tc.name {
					case "bad status ID":
						status(w, uuid.NewString(), final+`,"responses":[]`)
					case "wrong query":
						fmt.Fprintf(w, `{"id":%q,"searchText":"private",%s,"responses":[]}`, id, final)
					case "oversize":
						w.(http.Flusher).Flush()
						status(w, id, final+`,"responses":[]`+strings.Repeat(" ", 1<<20))
					case "invalid JSON":
						fmt.Fprint(w, key)
					case "Errored", canceledState:
						status(w, id, strings.Replace(final, "TimedOut", tc.name, 1)+`,"responses":[]`)
					case "missing responses":
						status(w, id, final)
					}
				case "DELETE":
					w.WriteHeader(204)
				}
			}}
			got, partial, err := d.client(t).Search(t.Context(), song())
			if err == nil || !partial || got == nil || len(got) != 0 || strings.Contains(err.Error(), key) || strings.Contains(err.Error(), "private") {
				t.Error("not safely refused")
			}
			d.check(t, tc.want)
		})
	}
}

func TestEmptyAndPartial(t *testing.T) {
	for _, reason := range []string{"TimedOut", "ResponseLimitReached", "FileLimitReached", "cleanup failure"} {
		t.Run(reason, func(t *testing.T) {
			d := daemon{reply: func(w http.ResponseWriter, r *http.Request, id string, n int) {
				switch r.Method {
				case "POST":
					status(w, id, `"state":"InProgress"`)
				case "GET":
					fields := final
					if reason != "cleanup failure" {
						fields = strings.Replace(fields, "TimedOut", reason, 1)
					}
					status(w, id, fields+`,"responses":[]`)
				case "DELETE":
					if reason == "cleanup failure" {
						http.Error(w, key, 500)
					} else {
						w.WriteHeader(204)
					}
				}
			}}
			got, partial, err := d.client(t).Search(t.Context(), song())
			if err != nil || partial != (reason != "TimedOut") || got == nil || len(got) != 0 {
				t.Error("unexpected empty result", partial, err)
			}
			d.check(t, "POST GET DELETE")
		})
	}
}

func TestNoDispatch(t *testing.T) {
	d := daemon{reply: func(http.ResponseWriter, *http.Request, string, int) { t.Error("dispatch") }}
	c := d.client(t)
	s := song()
	s.Title = key
	if _, _, err := c.Search(t.Context(), s); err == nil {
		t.Error("key in query")
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, _, err := c.Search(ctx, song()); err != context.Canceled {
		t.Error(err)
	}
	d.check(t, "")
}

func TestCancellationDuringCleanup(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	d := daemon{reply: func(w http.ResponseWriter, r *http.Request, id string, n int) {
		switch r.Method {
		case "POST":
			status(w, id, `"state":"Requested"`)
		case "GET":
			status(w, id, final+`,"responses":[]`)
		case "DELETE":
			cancel()
			w.WriteHeader(204)
		}
	}}
	if _, _, err := d.client(t).Search(ctx, song()); err != context.Canceled {
		t.Error("published after cancellation", err)
	}
	d.check(t, "POST GET DELETE")
}

func TestCancelBeforeSearchPersistence(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	// The gateway has received our POST, but slskd cannot find its ID yet.
	// Let the write land after two missing replies, regardless of their order.
	var saved, stopped bool
	d := daemon{reply: func(w http.ResponseWriter, r *http.Request, id string, n int) {
		if n == 1 && r.Method == http.MethodPost {
			cancel()
			<-r.Context().Done()
			return
		}
		if r.Method != http.MethodPut && r.Method != http.MethodDelete {
			t.Error("replayed a search or read results after cancellation")
			w.WriteHeader(400)
			return
		}
		if !saved {
			w.WriteHeader(404)
			if n == 3 {
				saved = true
			}
			return
		}
		if r.Method == http.MethodPut {
			stopped = true
			w.WriteHeader(200)
			return
		}
		if !stopped {
			t.Error("removed the record without stopping the search")
		}
		saved = false
		w.WriteHeader(204)
	}}
	if _, _, err := d.client(t).Search(ctx, song()); err != context.Canceled {
		t.Fatal(err)
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if !stopped || saved {
		t.Fatalf("late search still active or in history: %v", d.methods)
	}
}

func TestUnconfirmedSearchCleanupIsBounded(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	d := daemon{reply: func(w http.ResponseWriter, r *http.Request, id string, n int) {
		if n == 1 {
			cancel()
			<-r.Context().Done()
			return
		}
		if r.Method != http.MethodPut && r.Method != http.MethodDelete {
			t.Error("unexpected search or poll")
		}
		w.WriteHeader(404)
	}}
	c := d.client(t)
	start := time.Now()
	if _, _, err := c.Search(ctx, song()); err != context.Canceled {
		t.Fatal(err)
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if time.Since(start) > 5*time.Second || len(d.methods) > 10 || len(d.methods) < 4 {
		t.Fatalf("unexpected reconciliation window: %v", d.methods)
	}
}

func TestLostStartReplyAndStalledCancel(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	d := daemon{reply: func(w http.ResponseWriter, r *http.Request, id string, n int) {
		switch r.Method {
		case "POST":
			cancel()
			<-r.Context().Done()
		case "PUT":
			<-r.Context().Done()
		case "DELETE":
			w.WriteHeader(204)
		}
	}}
	if _, _, err := d.client(t).Search(ctx, song()); err != context.Canceled {
		t.Error(err)
	}
	d.check(t, "POST PUT DELETE")
}
