package podcast

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"strings"
	"testing"
)

func TestOperatorSources(t *testing.T) {
	for _, raw := range []string{"", "  ", "[]"} {
		sources, err := sourcesFromJSON(raw)
		if err != nil || len(sources) != 0 {
			t.Errorf("default should have no sources: %v", err)
		}
	}
	const one = `{"type":"rss","id":"night","url":"https://radio.example.com/shows","aliases":["nfm"]}`
	sources, err := sourcesFromJSON("[" + one + "]")
	if err != nil || len(sources) != 1 || sources[0].ID != "night" || sources[0].Aliases[0] != "nfm" {
		t.Fatalf("RSS source not admitted: %v", err)
	}
	for _, raw := range []string{
		"null", "[null]", "{}", "[" + one + "] []", "[" + one + "," + one + "]",
		"[" + one + "," + strings.Replace(one, "night", "another", 1) + "]",
		"[" + one + "," + strings.NewReplacer("night", "two", "radio.example.com", "Radio.Example.Com:443").Replace(one) + "]",
		"[" + strings.Replace(one, "rss", "shell", 1) + "]",
		"[" + strings.Replace(one, `"type"`, `"type":"web","type"`, 1) + "]",
		"[" + strings.Replace(one, `"aliases"`, `"arguments"`, 1) + "]",
		"[" + strings.Replace(one, `"nfm"`, `" "`, 1) + "]",
		"[" + strings.Replace(one, `"night"`, `"../night"`, 1) + "]",
		"[" + strings.Repeat(one+",", 12) + one + "]",
	} {
		if list, err := sourcesFromJSON(raw); err == nil || len(list) != 0 {
			t.Errorf("invalid source configuration accepted: %.80s", raw)
		}
	}
}

func TestEveryHopRequiresPublicHTTPS(t *testing.T) {
	for _, target := range []string{
		"file:///etc/hosts", "http://example.org/rss", "https://user:secret@example.org/rss", "https://localhost/rss",
		"https://127.0.0.1/", "https://[::1]/", "https://[::ffff:127.0.0.1]/", "https://intranet/", "https://100.90.2.3/",
		"https://169.254.169.254/", "https://[fe80::1%25lo0]/", "https://example.org:8443/", "https://test.local/",
		"https://example.org/a#fragment", "https://example.org/whi te", "https://example.org:/", "https://127.0.0.1:443/",
	} {
		raw := fmt.Sprintf(`[{"type":"rss","id":"x","url":%q}]`, target)
		if cfg, err := sourcesFromJSON(raw); err == nil || cfg != nil || strings.Contains(err.Error(), target) {
			t.Errorf("unsafe or disclosed config %q", target)
		}
		if strings.Contains(target, " ") {
			continue
		}
		client := publicClient()
		calls := 0
		client.Transport = roundTrip(func(req *http.Request) (*http.Response, error) {
			calls++
			if calls > 1 {
				t.Errorf("unsafe redirect followed: %q", target)
			}
			return &http.Response{StatusCode: 302, Header: http.Header{"Location": {target}}, Body: io.NopCloser(strings.NewReader("")), Request: req}, nil
		})
		req, err := http.NewRequestWithContext(t.Context(), http.MethodGet, "https://example.org/start", nil)
		if err != nil {
			t.Fatal(err)
		}
		res, err := client.Do(req)
		if err == nil {
			res.Body.Close()
			t.Errorf("expected rejection of %q", target)
		}
		if calls != 1 {
			t.Errorf("unexpected call count: %d", calls)
		}
	}
}

type roundTrip func(*http.Request) (*http.Response, error)

func (f roundTrip) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestPodcastTransportDoesNotUseProxyOrDialPrivateAddresses(t *testing.T) {
	transport := publicClient().Transport.(*http.Transport)
	if transport.Proxy != nil {
		t.Fatal("proxy may resolve the unchecked name")
	}
	for _, authority := range []string{"127.0.0.1:443", "[::ffff:127.0.0.1]:443", "10.0.0.1:443", "example.org:80"} {
		if conn, err := transport.DialContext(context.Background(), "tcp", authority); err == nil {
			conn.Close()
			t.Fatal(authority)
		}
	}
}
