package api

import (
	"bufio"
	"compress/gzip"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/radio"
)

const radioValidBody = `{"seedTrackIds":[7]}`

type radioIntakeReader struct {
	calls  atomic.Int32
	onRead func(context.Context)
}

func (r *radioIntakeReader) RadioCandidates(ctx context.Context, _ uuid.UUID, _ radio.Request) ([]radio.Seed, []radio.Candidate, error) {
	if r.onRead != nil {
		r.onRead(ctx)
	}
	r.calls.Add(1)
	return nil, nil, nil
}

func (*radioIntakeReader) CurrentRadioCandidates(context.Context, uuid.UUID, []radio.Match) (map[int64]bool, error) {
	panic("no positive candidates in this fixture")
}

func (*radioIntakeReader) CurrentRadioRecordings(context.Context, uuid.UUID, []radio.Match) (map[string]bool, error) {
	panic("no positive candidates in this fixture")
}

func radioIntakeRouter(h *RadioHandlers) *Router {
	svc := auth.NewService(nil, nil, radioFixtureSecret)
	return NewRouterWithConfig(&RouterConfig{AuthService: svc, AuthHandlers: auth.NewHandlers(svc), RadioHandlers: h, ResponseTransforms: true})
}

type radioIntakeSocket struct {
	net.Conn
	reader *bufio.Reader
	addr   string
}

func openRadioIntake(t *testing.T, server *httptest.Server) radioIntakeSocket {
	t.Helper()
	addr := server.Listener.Addr().String()
	c, err := (&net.Dialer{Timeout: time.Second}).DialContext(t.Context(), "tcp", addr)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = c.Close() })
	return radioIntakeSocket{Conn: c, reader: bufio.NewReader(c), addr: addr}
}

func (s radioIntakeSocket) write(t *testing.T, input string) {
	t.Helper()
	if err := s.SetWriteDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	if _, err := io.WriteString(s.Conn, input); err != nil {
		t.Fatal(err)
	}
}

func (s radioIntakeSocket) send(t *testing.T, token, framing, prefix string, expect bool) {
	t.Helper()
	var h strings.Builder
	fmt.Fprintf(&h, "POST %s HTTP/1.1\r\nHost: %s\r\nContent-Type: application/json\r\nAccept-Encoding: gzip\r\n", radioRecommendationsPath, s.addr)
	if token != "" {
		fmt.Fprintf(&h, "Authorization: Bearer %s\r\n", token)
	}
	if expect {
		h.WriteString("Expect: 100-continue\r\n")
	}
	s.write(t, h.String()+framing+"\r\n\r\n"+prefix)
}

func (s radioIntakeSocket) receive(t *testing.T, within time.Duration, want int) *http.Response {
	t.Helper()
	if err := s.SetReadDeadline(time.Now().Add(within)); err != nil {
		t.Fatal(err)
	}
	resp, err := http.ReadResponse(s.reader, &http.Request{Method: http.MethodPost})
	if err != nil {
		t.Fatalf("want HTTP %d before fixture deadline (%s): %v", want, within, err)
	}
	if resp.StatusCode != want {
		_ = resp.Body.Close()
		t.Fatalf("wire status = %d, want %d", resp.StatusCode, want)
	}
	return resp
}

func (s radioIntakeSocket) finishRefusal(t *testing.T, within time.Duration, status int) {
	t.Helper()
	resp := s.receive(t, within, status)
	if _, err := io.Copy(io.Discard, resp.Body); err != nil {
		_ = resp.Body.Close()
		t.Fatal(err)
	}
	_ = resp.Body.Close()
	if !resp.Close || resp.Header.Get("Cache-Control") != "private, no-store" {
		t.Fatalf("refused body must retire HTTP/1 connection: close=%v cache=%q", resp.Close, resp.Header.Get("Cache-Control"))
	}
	if _, err := s.reader.ReadByte(); !errors.Is(err, io.EOF) {
		t.Fatalf("bounded native HTTP body cleanup did not close socket: %v", err)
	}
}

func (s radioIntakeSocket) valid(t *testing.T, token string) {
	t.Helper()
	s.send(t, token, fmt.Sprintf("Content-Length: %d", len(radioValidBody)), radioValidBody, false)
	resp := s.receive(t, 2*time.Second, http.StatusOK)
	defer resp.Body.Close()
	if resp.Close || resp.Header.Get("Content-Encoding") != "gzip" || resp.Header.Get("Server-Timing") == "" || resp.Header.Get("Cache-Control") != "private, no-store" {
		t.Fatalf("normal response lost transforms or keep-alive: close=%v headers=%v", resp.Close, resp.Header)
	}
	unzip, err := gzip.NewReader(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	defer unzip.Close()
	body, err := io.ReadAll(unzip)
	if err != nil || string(body) != "{\"algorithmVersion\":\"owned-radio-v1\",\"recommendations\":[]}\n" {
		t.Fatalf("changed success wire: %s (%v)", body, err)
	}
}

func TestRadioIntakeBoundsRegisteredHTTP1(t *testing.T) {
	reader := &radioIntakeReader{}
	h := NewRadioHandlers(reader, nil)
	server := httptest.NewServer(radioIntakeRouter(h)) // no global timeouts
	defer server.Close()
	token := signNearbyTestToken(t, uuid.New(), radioFixtureSecret)

	t.Run("complete bodies preserve same connection and success bytes", func(t *testing.T) {
		s := openRadioIntake(t, server)
		s.valid(t, token)
		s.valid(t, token)
		if got := reader.calls.Load(); got != 2 {
			t.Fatalf("normal requests reached repository %d times", got)
		}
	})

	t.Run("supported JSON with withheld EOF expires before repository", func(t *testing.T) {
		before := reader.calls.Load()
		s := openRadioIntake(t, server)
		s.send(t, token, fmt.Sprintf("Content-Length: %d", len(radioValidBody)+1), "", true)
		interim := s.receive(t, time.Second, http.StatusContinue)
		_ = interim.Body.Close()   // positive witness that the server tried to read
		s.write(t, radioValidBody) // valid JSON, but the promised trailing space is withheld
		start := time.Now()
		s.finishRefusal(t, 3500*time.Millisecond, http.StatusBadRequest)
		t.Logf("withheld EOF refused and socket closed in %s", time.Since(start).Round(time.Millisecond))
		if reader.calls.Load() != before {
			t.Fatal("incomplete body reached repository")
		}
	})

	t.Run("early refusal does not await a trailing body", func(t *testing.T) {
		before := reader.calls.Load()
		const width = 120
		for _, c := range []struct {
			name, token, framing, prefix string
			status                       int
		}{
			{"unauthenticated", "", fmt.Sprintf("Content-Length: %d", width), "{", http.StatusUnauthorized},
			{"known oversize", token, fmt.Sprintf("Content-Length: %d", radioMaxRequestBytes+1), "{", http.StatusBadRequest},
			{"invalid syntax", token, fmt.Sprintf("Content-Length: %d", width), `{"unknown":`, http.StatusBadRequest},
			{"chunked oversize", token, "Transfer-Encoding: chunked", fmt.Sprintf("%x\r\n%s\r\n", radioMaxRequestBytes+1, strings.Repeat(" ", radioMaxRequestBytes+1)), http.StatusBadRequest},
		} {
			t.Run(c.name, func(t *testing.T) {
				s := openRadioIntake(t, server)
				s.send(t, c.token, c.framing, c.prefix, false)
				s.finishRefusal(t, time.Second, c.status)
			})
		}
		if reader.calls.Load() != before {
			t.Fatal("early refusal reached repository")
		}
	})

	t.Run("slots include body intake and recover after canceled senders", func(t *testing.T) {
		before := reader.calls.Load()
		holds := make([]radioIntakeSocket, radioRequestSlots)
		for i := range holds {
			holds[i] = openRadioIntake(t, server)
			holds[i].send(t, token, "Content-Length: 120", "", true)
			_ = holds[i].receive(t, time.Second, http.StatusContinue).Body.Close()
		}
		busy := openRadioIntake(t, server)
		busy.send(t, token, "Content-Length: 120", "{", true)
		// No 100 Continue and no read before the capacity refusal.
		busy.finishRefusal(t, time.Second, http.StatusServiceUnavailable)
		for _, s := range holds {
			// The actual client closes its send side before fulfilling the body.
			if err := s.Conn.(*net.TCPConn).CloseWrite(); err != nil {
				t.Fatal(err)
			}
			s.finishRefusal(t, time.Second, http.StatusBadRequest)
		}
		if reader.calls.Load() != before || len(h.slots) != 0 {
			t.Fatalf("canceled bodies reached repository or retained slots: calls=%d slots=%d", reader.calls.Load()-before, len(h.slots))
		}
		openRadioIntake(t, server).valid(t, token)
		if reader.calls.Load() != before+1 {
			t.Fatal("ordinary request was not admitted after cancellation")
		}
	})

	t.Run("unregistered route stays absent", func(t *testing.T) {
		server := httptest.NewServer(radioIntakeRouter(nil))
		defer server.Close()
		status, _, body := radioWirePost(t, server, radioRecommendationsPath, token, radioValidBody)
		if status != http.StatusNotFound || body != "404 page not found\n" {
			t.Fatalf("unregistered route status = %d body = %q", status, body)
		}
	})
}

type radioDeadlineRecorder struct {
	*httptest.ResponseRecorder
	set func(time.Time) error
}

func (w radioDeadlineRecorder) SetReadDeadline(deadline time.Time) error { return w.set(deadline) }

type radioEOFProbe struct {
	*strings.Reader
	beforeRead func()
	eof        bool
}

func (p *radioEOFProbe) Read(dst []byte) (n int, err error) {
	p.beforeRead()
	n, err = p.Reader.Read(dst)
	p.eof = errors.Is(err, io.EOF)
	return n, err
}

// The socket test proves response/cleanup timing. This recorder separately
// proves reset ordering: a native server can independently reset a deadline
// between requests, so keep-alive alone would not detect a missing reset.
func TestRadioIntakeClearsDeadlineOnlyAfterEOFAndBeforeRepository(t *testing.T) {
	for _, refuseReset := range []bool{false, true} {
		name := "read completes"
		if refuseReset {
			name = "reset fails closed"
		}
		t.Run(name, func(t *testing.T) {
			var installed, cleared, tightened bool
			body := &radioEOFProbe{Reader: strings.NewReader(radioValidBody), beforeRead: func() {
				if !installed || cleared {
					t.Error("body read without the intake deadline")
				}
			}}
			repo := &radioIntakeReader{onRead: func(ctx context.Context) {
				deadline, ok := ctx.Deadline()
				if !cleared || !ok || time.Until(deadline) <= 3*time.Second {
					t.Error("repository did not receive a fresh work budget after intake")
				}
			}}
			w := radioDeadlineRecorder{ResponseRecorder: httptest.NewRecorder(), set: func(deadline time.Time) error {
				switch {
				case deadline.IsZero():
					if !installed || !body.eof {
						t.Fatal("body deadline cleared before EOF")
					}
					if refuseReset {
						return http.ErrNotSupported
					}
					cleared = true
				case !installed:
					installed = deadline.After(time.Now())
				default:
					tightened = !deadline.After(time.Now())
				}
				return nil
			}}
			request := httptest.NewRequest(http.MethodPost, radioRecommendationsPath, body)
			request.Header.Set("Authorization", "Bearer "+signNearbyTestToken(t, uuid.New(), radioFixtureSecret))
			radioIntakeRouter(NewRadioHandlers(repo, nil)).ServeHTTP(w, request)
			if refuseReset {
				if w.Code != http.StatusServiceUnavailable || cleared || !tightened || repo.calls.Load() != 0 || w.Header().Get("Connection") != "close" {
					t.Fatalf("failed reset escaped cleanup: status=%d cleared=%t tightened=%t repo=%d", w.Code, cleared, tightened, repo.calls.Load())
				}
				return
			}
			if w.Code != http.StatusOK || !cleared || tightened || repo.calls.Load() != 1 || w.Header().Get("Connection") != "" {
				t.Fatalf("complete body did not clear normally: status=%d cleared=%t tightened=%t repo=%d", w.Code, cleared, tightened, repo.calls.Load())
			}
		})
	}
}

type radioReadProbe struct{ reads int }

func (p *radioReadProbe) Read([]byte) (int, error) { p.reads++; return 0, io.EOF }
func (*radioReadProbe) Close() error               { return nil }

func TestRadioIntakeMissingControllerRefusesBeforeBody(t *testing.T) {
	reader := &radioIntakeReader{}
	router := radioIntakeRouter(NewRadioHandlers(reader, nil))
	body := &radioReadProbe{}
	req := httptest.NewRequest(http.MethodPost, radioRecommendationsPath, body)
	req.Header.Set("Authorization", "Bearer "+signNearbyTestToken(t, uuid.New(), radioFixtureSecret))
	w := httptest.NewRecorder() // intentionally has no network deadline capability
	router.ServeHTTP(w, req)
	if w.Code != http.StatusServiceUnavailable || w.Header().Get("Connection") != "close" || body.reads != 0 || reader.calls.Load() != 0 {
		t.Fatalf("missing deadline entered intake: status=%d close=%q reads=%d repo=%d", w.Code, w.Header().Get("Connection"), body.reads, reader.calls.Load())
	}
}
