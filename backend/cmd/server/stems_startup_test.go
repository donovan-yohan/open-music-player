package main

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/openmusicplayer/backend/internal/stems"
)

const readyStemsHealth = `{
  "status": "healthy",
  "worker": "stemsep-worker",
  "worker_version": "2026-08-30-1",
  "channel_set": "stems5-hybrid-v1",
  "stem_model_version": "audio-separator-htdemucs-ft-4s-v1+lr4-180",
  "stem_model_versions": {
    "stems4-demucs-v1": "audio-separator-htdemucs-ft-4s-v1",
    "stems5-hybrid-v1": "audio-separator-htdemucs-ft-4s-v1+lr4-180"
  },
  "inference_provider": "audio-separator",
  "inference_provider_version": "0.47.0",
  "model_family": "demucs",
  "model_name": "htdemucs_ft",
  "model_config_sha256": "69470b8c1bbd674437b51bc9fb491327a10ab0396b702c93389b9cf750016346",
  "model_weight_sha256": {
    "f7e0c4bc-ba3fe64a.th": "ba3fe64ae8ef66ac9a4857222ce48efbdc5eb3ad375cb79dd13debee5aaa4066",
    "d12395a8-e57c48e6.th": "e57c48e6b0e38af4f7118d7bd08c49f0a0c0edf7d09143bdd902ea0d237303e6",
    "92cfc3b6-ef3bcb9c.th": "ef3bcb9c8b40d14ae5d51b6db2587339cc12c6b77c0be151ce6d69002e087bf2",
    "04573f0d-f3cf25b2.th": "f3cf25b222c4eed7cd49dd8b2c9597d50c18bd154090f7b919cfa5f93cf22c49"
  },
  "output_mapping": {
    "vocals": "omp-vocals.wav",
    "drums": "omp-drums.wav",
    "bass": "omp-bass.wav",
    "other": "omp-other.wav"
  },
  "device": "cpu"
}`

func TestStemsStartupLateWorker(t *testing.T) {
	var requests atomic.Int32
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		if r.Method != http.MethodGet || r.URL.Path != "/worker/health" || r.Header.Get("Authorization") != "Bearer test-token" {
			t.Error("unexpected stems health request")
		}
		fmt.Fprint(w, readyStemsHealth)
	}))
	addr := server.Listener.Addr().String()
	server.Listener.Close()
	// Bring up the same endpoint only after observing a real TCP refusal.
	var refused atomic.Bool
	transport := &http.Transport{DialContext: func(ctx context.Context, network, address string) (net.Conn, error) {
		conn, err := (&net.Dialer{}).DialContext(ctx, network, address)
		if errors.Is(err, syscall.ECONNREFUSED) && refused.CompareAndSwap(false, true) {
			listener, listenErr := net.Listen("tcp", addr)
			if listenErr != nil {
				return nil, listenErr
			}
			server.Listener = listener
			server.Start()
		}
		return conn, err
	}}
	defer server.Close()
	defer transport.CloseIdleConnections()
	client, err := stems.NewServiceClient(stems.ServiceConfig{Enabled: true, BaseURL: "http://" + addr + "/worker", AuthToken: "test-token", Client: &http.Client{Transport: transport}})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	start := time.Now()
	if err := checkStemsStartup(ctx, client); err != nil {
		t.Fatalf("late worker rejected: %v", err)
	}
	if !refused.Load() || requests.Load() != 1 || time.Since(start) < 200*time.Millisecond {
		t.Fatalf("refused=%v requests=%d elapsed=%v", refused.Load(), requests.Load(), time.Since(start))
	}
}

func TestStemsStartupRefusesPermanentFailures(t *testing.T) {
	for _, tc := range []struct {
		name   string
		status int
		body   string
	}{
		{"access", 403, "unavailable"},
		{"malformed", 200, `{"status":`},
		{"missing identity", 200, `{"status":"healthy"}`},
		{"worker drift", 200, strings.Replace(readyStemsHealth, "stemsep-worker", "other", 1)},
		{"model drift", 200, strings.Replace(readyStemsHealth, "htdemucs_ft", "different", 1)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var requests atomic.Int32
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if requests.Add(1) == 1 {
					w.WriteHeader(tc.status)
					fmt.Fprint(w, tc.body)
					return
				}
				fmt.Fprint(w, readyStemsHealth)
			}))
			defer server.Close()
			client, err := stems.NewServiceClient(stems.ServiceConfig{Enabled: true, BaseURL: server.URL})
			if err != nil {
				t.Fatal(err)
			}
			if err := checkStemsStartup(context.Background(), client); err == nil || requests.Load() != 1 {
				t.Fatalf("err=%v requests=%d", err, requests.Load())
			}
		})
	}
}

func TestStemsStartupNeverReady(t *testing.T) {
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		w.WriteHeader(http.StatusServiceUnavailable)
	}))
	defer server.Close()
	client, err := stems.NewServiceClient(stems.ServiceConfig{Enabled: true, BaseURL: server.URL})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 850*time.Millisecond)
	defer cancel()
	start := time.Now()
	err = checkStemsStartup(ctx, client)
	if !errors.Is(err, context.DeadlineExceeded) || requests.Load() < 2 || requests.Load() > 4 || time.Since(start) > 2*time.Second {
		t.Fatalf("err=%v requests=%d elapsed=%v", err, requests.Load(), time.Since(start))
	}
}

func TestStemsStartupCanceled(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		cancel()
		<-r.Context().Done()
	}))
	defer server.Close()
	client, err := stems.NewServiceClient(stems.ServiceConfig{Enabled: true, BaseURL: server.URL})
	if err != nil {
		t.Fatal(err)
	}
	if err := checkStemsStartup(ctx, client); !errors.Is(err, context.Canceled) || requests.Load() != 1 {
		t.Fatalf("err=%v requests=%d", err, requests.Load())
	}
}
