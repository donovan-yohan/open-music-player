package analyzer

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"
)

func TestNewServiceClientDisabledWithoutBaseURL(t *testing.T) {
	client, err := NewServiceClient(ServiceConfig{})
	if err != nil {
		t.Fatalf("NewServiceClient returned error: %v", err)
	}
	if client != nil {
		t.Fatalf("NewServiceClient returned client when disabled: %#v", client)
	}
}

func TestSourceTimingRequestWithOlderWorkerContract(t *testing.T) {
	for _, tc := range []struct {
		name       string
		optIn      bool
		timeout    time.Duration
		wantHeader bool
	}{
		{"disabled", false, 5 * time.Second, false},
		{"missing-deadline", true, -1, false},
		{"no-slack", true, time.Second, false},
		{"opt-in", true, 5 * time.Second, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if got := r.Header.Get(SourceTimingDeadlineHeader); (got != "") != tc.wantHeader {
					t.Errorf("optional deadline header = %q, expect presence %v", got, tc.wantHeader)
				}
				if got := r.Header.Get(SourceTimingBudgetHeader); (got != "") != tc.wantHeader {
					t.Errorf("optional budget header = %q, expect presence %v", got, tc.wantHeader)
				}
				// The old worker ignores unknown headers and emits no timing proof.
				// Ensure the client has not changed the ordinary JSON request at all.
				var body struct {
					SchemaVersion int    `json:"schema_version"`
					TrackID       int64  `json:"track_id"`
					StorageKey    string `json:"storage_key"`
				}
				dec := json.NewDecoder(r.Body)
				dec.DisallowUnknownFields()
				if err := dec.Decode(&body); err != nil || body.SchemaVersion != SchemaVersion || body.TrackID != 42 || body.StorageKey != "test" {
					t.Errorf("old request contract: %+v (%v)", body, err)
					w.WriteHeader(http.StatusBadRequest)
					return
				}
				_, _ = w.Write([]byte(`{"schema_version":1,"summary":{"duration_ms":10},"provenance":{"analyzer":"old","analyzer_version":"old-v1"}}`))
			}))
			defer server.Close()
			client, err := NewServiceClient(ServiceConfig{Enabled: true, BaseURL: server.URL,
				Client: &http.Client{Timeout: tc.timeout}, SourceTimingProof: tc.optIn})
			if err != nil {
				t.Fatal(err)
			}
			result, err := client.Analyze(context.Background(), Request{TrackID: 42, StorageKey: "test"})
			if err != nil || string(result.SummaryJSON) != `{"duration_ms":10}` || result.Analyzer != "old" {
				t.Fatalf("ordinary older-worker response not retained: %+v (%v)", result, err)
			}
		})
	}
}

func TestServiceClientPostsAnalyzerContractAndParsesResponse(t *testing.T) {
	fixture, err := os.ReadFile("testdata/synthetic_analysis.json")
	if err != nil {
		t.Fatalf("read fixture: %v", err)
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			t.Fatalf("method = %s, want POST", r.Method)
		}
		if r.URL.Path != "/analyze" {
			t.Fatalf("path = %s, want /analyze", r.URL.Path)
		}
		if got := r.Header.Get("Authorization"); got != "Bearer secret-token" {
			t.Fatalf("Authorization = %q", got)
		}
		var payload serviceRequest
		if err := json.NewDecoder(r.Body).Decode(&payload); err != nil {
			t.Fatalf("decode request: %v", err)
		}
		if payload.TrackID != 77 || payload.StorageKey != "tracks/user/song.wav" || payload.SourceType != "youtube" {
			t.Fatalf("payload = %#v", payload)
		}
		if payload.ExpectedAnalyzer != "fixture" || payload.ExpectedAnalyzerVersion != "fixture-v2" {
			t.Fatalf("expected analyzer identity missing from payload: %#v", payload)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(fixture)
	}))
	defer server.Close()

	client, err := NewServiceClient(ServiceConfig{
		Enabled:   true,
		BaseURL:   server.URL,
		AuthToken: "secret-token",
		Timeout:   time.Second,
	})
	if err != nil {
		t.Fatalf("NewServiceClient returned error: %v", err)
	}
	result, err := client.Analyze(context.Background(), Request{
		TrackID:                 77,
		StorageKey:              "tracks/user/song.wav",
		SourceURL:               "https://youtu.be/example",
		SourceType:              "youtube",
		DurationMs:              197500,
		Title:                   "Fixture Song",
		Artist:                  "Fixture Artist",
		SchemaVersion:           SchemaVersion,
		ExpectedAnalyzer:        "fixture",
		ExpectedAnalyzerVersion: "fixture-v2",
	})
	if err != nil {
		t.Fatalf("Analyze returned error: %v", err)
	}
	if result.SchemaVersion != SchemaVersion {
		t.Fatalf("schema version = %d, want %d", result.SchemaVersion, SchemaVersion)
	}
	var summary map[string]interface{}
	if err := json.Unmarshal(result.SummaryJSON, &summary); err != nil {
		t.Fatalf("summary json invalid: %v", err)
	}
	if _, ok := summary["bpm"]; !ok {
		t.Fatalf("summary missing bpm: %s", result.SummaryJSON)
	}
	waveform := summary["waveform"].(map[string]interface{})
	if _, ok := waveform["peaks"]; ok {
		t.Fatal("analyzer fixture summary double-ships detail peaks")
	}
	channels := waveform["channels"].(map[string]interface{})
	if channels["channel_set"] != "bands3-v1" || channels["audio_ref"] != nil {
		t.Fatalf("channels contract = %#v", channels)
	}
	values := channels["values"].(map[string]interface{})
	var sharedScalar interface{}
	for _, name := range []string{"low", "mid", "high"} {
		descriptor := values[name].(map[string]interface{})
		normalization := descriptor["normalization"].(map[string]interface{})
		if sharedScalar == nil {
			sharedScalar = normalization["scalar"]
		} else if normalization["scalar"] != sharedScalar {
			t.Fatalf("%s normalization scalar = %#v, want %#v", name, normalization["scalar"], sharedScalar)
		}
	}
	var artifacts map[string]interface{}
	if err := json.Unmarshal(result.ArtifactsJSON, &artifacts); err != nil {
		t.Fatalf("artifacts json invalid: %v", err)
	}
	if _, ok := artifacts["channels"]; !ok {
		t.Fatalf("artifacts missing channels: %s", result.ArtifactsJSON)
	}
	if _, ok := artifacts["spectral_bands"]; !ok {
		t.Fatalf("artifacts missing legacy spectral_bands dual write: %s", result.ArtifactsJSON)
	}
	var provenance map[string]interface{}
	if err := json.Unmarshal(result.ProvenanceJSON, &provenance); err != nil {
		t.Fatalf("provenance json invalid: %v", err)
	}
	if provenance["analyzer"] != "fixture" {
		t.Fatalf("provenance analyzer = %#v, want fixture", provenance["analyzer"])
	}
}

func TestServiceClientAcceptsPersistenceJSONFieldNames(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte("{\"schema_version\":1,\"summary_json\":{\"bpm\":{\"value\":128}},\"artifacts_json\":{},\"provenance_json\":{\"analyzer\":\"fake\",\"analyzer_version\":\"v1\"}}"))
	}))
	defer server.Close()

	client, err := NewServiceClient(ServiceConfig{Enabled: true, BaseURL: server.URL})
	if err != nil {
		t.Fatalf("NewServiceClient returned error: %v", err)
	}
	result, err := client.Analyze(context.Background(), Request{TrackID: 1, StorageKey: "tracks/fixture.wav"})
	if err != nil {
		t.Fatalf("Analyze returned error: %v", err)
	}
	if string(result.SummaryJSON) != "{\"bpm\":{\"value\":128}}" {
		t.Fatalf("summary_json = %s", result.SummaryJSON)
	}
}

func TestServiceClientMapsUnsupportedStatuses(t *testing.T) {
	for _, status := range []int{http.StatusUnsupportedMediaType, http.StatusUnprocessableEntity} {
		t.Run(fmt.Sprintf("status_%d", status), func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				http.Error(w, "codec unsupported", status)
			}))
			defer server.Close()

			client, err := NewServiceClient(ServiceConfig{Enabled: true, BaseURL: server.URL})
			if err != nil {
				t.Fatalf("NewServiceClient returned error: %v", err)
			}
			_, err = client.Analyze(context.Background(), Request{TrackID: 1, StorageKey: "tracks/fixture.wav"})
			if !errors.Is(err, ErrUnsupported) {
				t.Fatalf("Analyze error = %v, want ErrUnsupported", err)
			}
		})
	}
}

func TestServiceClientRejectsNonSuccessStatus(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "analyzer exploded", http.StatusInternalServerError)
	}))
	defer server.Close()

	client, err := NewServiceClient(ServiceConfig{Enabled: true, BaseURL: server.URL})
	if err != nil {
		t.Fatalf("NewServiceClient returned error: %v", err)
	}
	_, err = client.Analyze(context.Background(), Request{TrackID: 1, StorageKey: "tracks/fixture.wav"})
	if err == nil || errors.Is(err, ErrUnsupported) || !strings.Contains(err.Error(), "500") {
		t.Fatalf("Analyze error = %v, want non-unsupported 500 failure", err)
	}
}

func TestServiceClientRejectsMalformedJSON(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"schema_version":1,"summary":`))
	}))
	defer server.Close()

	client, err := NewServiceClient(ServiceConfig{Enabled: true, BaseURL: server.URL})
	if err != nil {
		t.Fatalf("NewServiceClient returned error: %v", err)
	}
	_, err = client.Analyze(context.Background(), Request{TrackID: 1, StorageKey: "tracks/fixture.wav"})
	if err == nil || !strings.Contains(err.Error(), "parse analyzer response") {
		t.Fatalf("Analyze error = %v, want parse analyzer response", err)
	}
}

func TestServiceClientRejectsMissingSummary(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"schema_version":1,"artifacts":{},"provenance":{}}`))
	}))
	defer server.Close()

	client, err := NewServiceClient(ServiceConfig{Enabled: true, BaseURL: server.URL})
	if err != nil {
		t.Fatalf("NewServiceClient returned error: %v", err)
	}
	_, err = client.Analyze(context.Background(), Request{TrackID: 1, StorageKey: "tracks/fixture.wav"})
	if err == nil || !strings.Contains(err.Error(), "missing summary") {
		t.Fatalf("Analyze error = %v, want missing summary", err)
	}
}

func TestServiceClientRejectsResultFromUnexpectedAnalyzerVersion(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"schema_version":1,"summary":{},"artifacts":{},"provenance":{"analyzer":"omp-mir-analyzer","analyzer_version":"old-version"}}`))
	}))
	defer server.Close()

	client, err := NewServiceClient(ServiceConfig{Enabled: true, BaseURL: server.URL})
	if err != nil {
		t.Fatalf("NewServiceClient returned error: %v", err)
	}
	_, err = client.Analyze(context.Background(), Request{
		TrackID:                 1,
		StorageKey:              "tracks/fixture.wav",
		ExpectedAnalyzer:        "omp-mir-analyzer",
		ExpectedAnalyzerVersion: "2026-07-11-3",
	})
	if err == nil || !strings.Contains(err.Error(), "does not match expected") {
		t.Fatalf("Analyze error = %v, want analyzer identity mismatch", err)
	}
}

func TestServiceClientCanonicalizesWireAndStoredIdentityPair(t *testing.T) {
	const name, version = "Opaque-Analyzer", "Opaque-v2"
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req serviceRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.ExpectedAnalyzer != name || req.ExpectedAnalyzerVersion != version {
			t.Errorf("request did not use canonical pair: %+v %v", req, err)
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		_, _ = w.Write([]byte(`{"schema_version":1,"summary":{},"provenance":{"analyzer":" \tOpaque-Analyzer","analyzer_version":"Opaque-v2\r ","other":{"model":"verbatim"}}}`))
	}))
	defer server.Close()
	client, err := NewServiceClient(ServiceConfig{Enabled: true, BaseURL: server.URL})
	if err != nil {
		t.Fatal(err)
	}
	result, err := client.Analyze(context.Background(), Request{TrackID: 1, StorageKey: "fixture.wav", ExpectedAnalyzer: " " + name + "\n", ExpectedAnalyzerVersion: "\t" + version})
	if err != nil {
		t.Fatal(err)
	}
	if result.Analyzer != name || result.AnalyzerVersion != version {
		t.Fatalf("typed result did not use canonical pair: %+v", result)
	}
	var provenance struct {
		Analyzer string `json:"analyzer"`
		Version  string `json:"analyzer_version"`
		Other    struct {
			Model string `json:"model"`
		} `json:"other"`
	}
	if err := json.Unmarshal(result.ProvenanceJSON, &provenance); err != nil || provenance.Analyzer != name || provenance.Version != version || provenance.Other.Model != "verbatim" {
		t.Fatalf("result provenance lost canonical identity or unrelated evidence: %s %v", result.ProvenanceJSON, err)
	}
}

func TestServiceClientCanonicalizesCaseFoldIdentityAliases(t *testing.T) {
	const name, version = "Opaque-Analyzer", "Opaque-v2"
	for _, tc := range []struct{ name, wire string }{
		{"unicode_alias_overwrites_after_rewrite", `"Analyzer":"old","analyzer":"Opaque-Analyzer","analyzer_version":"old","analyzer_verſion":" Opaque-v2 "`},
		{"already_trimmed_alias_only", `"Analyzer":"Opaque-Analyzer","Analyzer_Verſion":"Opaque-v2"`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				_, _ = w.Write([]byte(`{"schema_version":1,"summary":{},"provenance":{` + tc.wire + `,"other":{"model":"verbatim"},"analyzer_verſion_note":"preserved"}}`))
			}))
			defer server.Close()
			client, err := NewServiceClient(ServiceConfig{Enabled: true, BaseURL: server.URL})
			if err != nil {
				t.Fatal(err)
			}
			result, err := client.Analyze(context.Background(), Request{TrackID: 1, ExpectedAnalyzer: name, ExpectedAnalyzerVersion: version})
			if err != nil || result.Analyzer != name || result.AnalyzerVersion != version {
				t.Fatalf("wire result did not validate against the expected pair: %+v %v", result, err)
			}
			decodedName, decodedVersion, err := IdentityFromProvenance(result.ProvenanceJSON)
			if err != nil || decodedName != name || decodedVersion != version {
				t.Errorf("second identity decode differs from validated pair: %q@%q %v", decodedName, decodedVersion, err)
			}
			var fields map[string]json.RawMessage
			if err := json.Unmarshal(result.ProvenanceJSON, &fields); err != nil || len(fields) != 4 ||
				string(fields["analyzer"]) != `"Opaque-Analyzer"` || string(fields["analyzer_version"]) != `"Opaque-v2"` ||
				string(fields["other"]) != `{"model":"verbatim"}` || string(fields["analyzer_verſion_note"]) != `"preserved"` {
				t.Fatalf("serialized provenance must have only canonical identity plus unchanged unrelated keys: %s %v", result.ProvenanceJSON, err)
			}
		})
	}
}

func TestServiceClientRejectsBlankResultIdentity(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"schema_version":1,"summary":{},"artifacts":{},"provenance":{"analyzer":"","analyzer_version":""}}`))
	}))
	defer server.Close()

	client, err := NewServiceClient(ServiceConfig{Enabled: true, BaseURL: server.URL})
	if err != nil {
		t.Fatalf("NewServiceClient returned error: %v", err)
	}
	_, err = client.Analyze(context.Background(), Request{TrackID: 1, StorageKey: "tracks/fixture.wav"})
	if err == nil || !strings.Contains(err.Error(), "missing analyzer identity") {
		t.Fatalf("Analyze error = %v, want missing analyzer identity", err)
	}
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(req *http.Request) (*http.Response, error) {
	return f(req)
}

func TestServiceClientReportsTransportFailure(t *testing.T) {
	client, err := NewServiceClient(ServiceConfig{
		Enabled: true,
		BaseURL: "http://analyzer.invalid",
		Client: &http.Client{Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			return nil, errors.New("dial failed")
		})},
	})
	if err != nil {
		t.Fatalf("NewServiceClient returned error: %v", err)
	}
	_, err = client.Analyze(context.Background(), Request{TrackID: 1, StorageKey: "tracks/fixture.wav"})
	if err == nil || !strings.Contains(err.Error(), "call analyzer service") {
		t.Fatalf("Analyze error = %v, want transport failure", err)
	}
}

func TestServiceClientRejectsOversizeResponse(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"schema_version":1,"summary":{"bpm":{"value":128}}}` + strings.Repeat(" ", maxAnalyzerResponseBytes)))
	}))
	defer server.Close()

	client, err := NewServiceClient(ServiceConfig{Enabled: true, BaseURL: server.URL})
	if err != nil {
		t.Fatalf("NewServiceClient returned error: %v", err)
	}
	result, err := client.Analyze(context.Background(), Request{TrackID: 1, StorageKey: "tracks/fixture.wav"})
	if err == nil || !strings.Contains(err.Error(), "exceeds") {
		if err == nil {
			t.Fatalf("Analyze accepted oversize response; result summary = %s", result.SummaryJSON)
		}
		t.Fatalf("Analyze error = %v, want response size failure", err)
	}
}

func TestServiceClientInfoReturnsVersionedAnalyzerIdentity(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			t.Fatalf("method = %s, want GET", r.Method)
		}
		if r.URL.Path != "/analyzer/health" {
			t.Fatalf("path = %s, want /analyzer/health", r.URL.Path)
		}
		if got := r.Header.Get("Authorization"); got != "Bearer secret-token" {
			t.Fatalf("Authorization = %q", got)
		}
		_, _ = w.Write([]byte(`{"status":"healthy","analyzer":"omp-mir-analyzer","analyzer_version":"2026-07-11-3","tempo_model":"beat-this-v3","key_model":"librosa-v1","spectral_provenance":"librosa-mel-bands-v2","spectral_channel_set":"bands3-v1"}`))
	}))
	defer server.Close()

	client, err := NewServiceClient(ServiceConfig{
		Enabled:   true,
		BaseURL:   server.URL + "/analyzer",
		AuthToken: "secret-token",
	})
	if err != nil {
		t.Fatalf("NewServiceClient returned error: %v", err)
	}
	info, err := client.Info(context.Background())
	if err != nil {
		t.Fatalf("Info returned error: %v", err)
	}
	if info.Analyzer != "omp-mir-analyzer" || info.AnalyzerVersion != "2026-07-11-3" {
		t.Fatalf("Info = %#v, want analyzer identity", info)
	}
	if info.SpectralProvenance != "librosa-mel-bands-v2" || info.SpectralChannelSet != "bands3-v1" {
		t.Fatalf("Info = %#v, want spectral identity", info)
	}
}

func TestServiceClientInfoRejectsMissingAnalyzerIdentity(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"status":"healthy","analyzer_version":"2026-07-11-3"}`))
	}))
	defer server.Close()

	client, err := NewServiceClient(ServiceConfig{Enabled: true, BaseURL: server.URL})
	if err != nil {
		t.Fatalf("NewServiceClient returned error: %v", err)
	}
	if _, err := client.Info(context.Background()); err == nil || !strings.Contains(err.Error(), "identity") {
		t.Fatalf("Info error = %v, want missing identity error", err)
	}
}

func TestServiceClientInfoRejectsUnhealthyStatus(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"status":"starting","analyzer":"omp-mir-analyzer","analyzer_version":"2026-07-11-3","tempo_model":"tempo-v3","key_model":"key-v1"}`))
	}))
	defer server.Close()

	client, err := NewServiceClient(ServiceConfig{Enabled: true, BaseURL: server.URL})
	if err != nil {
		t.Fatalf("NewServiceClient returned error: %v", err)
	}
	if _, err := client.Info(context.Background()); err == nil || !strings.Contains(err.Error(), "status") {
		t.Fatalf("Info error = %v, want unhealthy status error", err)
	}
}

func TestServiceClientInfoRejectsBlankModelIdentity(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"status":"healthy","analyzer":"omp-mir-analyzer","analyzer_version":"2026-07-11-3","tempo_model":"","key_model":"key-v1","spectral_provenance":"librosa-mel-bands-v2","spectral_channel_set":"bands3-v1"}`))
	}))
	defer server.Close()

	client, err := NewServiceClient(ServiceConfig{Enabled: true, BaseURL: server.URL})
	if err != nil {
		t.Fatalf("NewServiceClient returned error: %v", err)
	}
	if _, err := client.Info(context.Background()); err == nil || !strings.Contains(err.Error(), "model identity") {
		t.Fatalf("Info error = %v, want missing model identity error", err)
	}
}

func TestServiceClientInfoRejectsBlankSpectralIdentity(t *testing.T) {
	for _, response := range []string{
		`{"status":"healthy","analyzer":"omp-mir-analyzer","analyzer_version":"2026-07-11-3","tempo_model":"tempo-v3","key_model":"key-v1","spectral_channel_set":"bands3-v1"}`,
		`{"status":"healthy","analyzer":"omp-mir-analyzer","analyzer_version":"2026-07-11-3","tempo_model":"tempo-v3","key_model":"key-v1","spectral_provenance":"librosa-mel-bands-v2","spectral_channel_set":""}`,
	} {
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			_, _ = w.Write([]byte(response))
		}))

		client, err := NewServiceClient(ServiceConfig{Enabled: true, BaseURL: server.URL})
		if err != nil {
			server.Close()
			t.Fatalf("NewServiceClient returned error: %v", err)
		}
		_, infoErr := client.Info(context.Background())
		server.Close()
		if infoErr == nil || !strings.Contains(infoErr.Error(), "spectral identity") {
			t.Fatalf("Info error = %v, want missing spectral identity error", infoErr)
		}
	}
}

func TestServiceClientSeparatesACutOffAnswerFromARefusal(t *testing.T) {
	for _, tc := range []struct {
		status      int
		noAnswer    bool
		unsupported bool
	}{
		{status: http.StatusOK, noAnswer: true},
		{status: http.StatusInternalServerError},
		{status: http.StatusUnprocessableEntity, unsupported: true},
	} {
		t.Run(http.StatusText(tc.status), func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.Header().Set("Content-Length", "1000")
				w.WriteHeader(tc.status)
				_, _ = io.WriteString(w, `{"error":`)
				_ = http.NewResponseController(w).Flush()
				panic(http.ErrAbortHandler)
			}))
			defer server.Close()
			client, err := NewServiceClient(ServiceConfig{Enabled: true, BaseURL: server.URL})
			if err != nil {
				t.Fatal(err)
			}
			_, err = client.Analyze(context.Background(), Request{TrackID: 7})
			if err == nil || errors.Is(err, ErrNoAnswer) != tc.noAnswer || errors.Is(err, ErrUnsupported) != tc.unsupported {
				t.Fatalf("error = %v, want no answer %t, unsupported %t", err, tc.noAnswer, tc.unsupported)
			}
		})
	}
}
