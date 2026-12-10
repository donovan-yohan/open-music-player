//go:build soundq_stem_replay

package api

// Opt-in peer of the mounted Queue test. Uses the ordinary authenticated router,
// real revision repository over the existing SQL fixture, and TLS-only private
// object reads. No connected services, worker invocation, or user credentials.
import (
	"bufio"
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/auth"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/stems"
)

type estimateStore struct {
	*heldStemRevisionStorage
	origin string
}

func (s estimateStore) PresignGetObject(_ context.Context, key string, _ time.Duration) (string, error) {
	if _, ok := s.sizes[key]; !ok {
		return "", fmt.Errorf("unowned key")
	}
	return s.origin + "/" + key, nil
}
func TestEstimatedStemLoopback(t *testing.T) {
	root, handshake := os.Getenv("SOUNDQ_STEM_PAIR"), os.Getenv("SOUNDQ_STEM_HANDSHAKE")
	if root == "" || handshake == "" {
		t.Skip("private compiled Queue peer only")
	}
	mode := os.Getenv("SOUNDQ_STEM_CASE")
	files := map[string]string{}
	objects := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		p, ok := files[strings.TrimPrefix(r.URL.Path, "/")]
		if !ok || r.Method != "GET" || r.Header.Get("Authorization") != "" {
			http.NotFound(w, r)
			return
		}
		http.ServeFile(w, r, p)
	}))
	defer objects.Close()
	routers := map[int64]*Router{}
	owner := uuid.New()
	for _, side := range []string{"A", "B"} {
		dir := filepath.Join(root, side)
		payload, err := os.ReadFile(filepath.Join(dir, "worker.json"))
		if err != nil {
			t.Fatal(err)
		}
		var m stems.Manifest
		if err = json.Unmarshal(payload, &m); err != nil {
			t.Fatal(err)
		}
		// The historical sealed pair reports "unknown": preserve its actual
		// negative in sealed-version. The separate learned-master case also
		// seeds the exact worker bytes, including the installed version. Only
		// historical synthetic controls may substitute a version below.
		if mode != "sealed-version" && mode != "learned master" {
			var p map[string]any
			if err := json.Unmarshal(m.Provenance, &p); err != nil {
				t.Fatal(err)
			}
			provider := p["inference_provider"].(map[string]any)
			if provider["version"] != "unknown" {
				t.Fatal("unexpected sealed provider report")
			}
			provider["version"] = stems.InferenceProviderVersion
			if mode == "missing-version" {
				delete(provider, "version")
			}
			if mode == "wrong-version" {
				provider["version"] = "0.46.9"
			}
			m.Provenance, _ = json.Marshal(p)
			payload, _ = json.Marshal(m)
		}
		if mode == "unpinned" {
			var p map[string]any
			if err := json.Unmarshal(m.Provenance, &p); err != nil {
				t.Fatal(err)
			}
			p["model"].(map[string]any)["weights"].(map[string]any)["04573f0d-f3cf25b2.th"] = strings.Repeat("0", 64)
			m.Provenance, _ = json.Marshal(p)
			payload, _ = json.Marshal(m)
		}
		if side == "A" && mode == "swapped" {
			var a, p map[string]any
			if json.Unmarshal(m.Artifacts, &a) != nil || json.Unmarshal(m.Provenance, &p) != nil {
				t.Fatal("manifest")
			}
			roles := map[string]map[string]any{}
			for _, v := range a["objects"].([]any) {
				o := v.(map[string]any)
				roles[o["channel"].(string)] = o
			}
			v, b := roles["vocals"], roles["melody"]
			for _, k := range []string{"sha256", "bytes"} {
				v[k], b[k] = b[k], v[k]
			}
			hashes := p["reconstruction_landmarks"].(map[string]any)["member_sha256"].(map[string]any)
			for _, o := range []map[string]any{v, b} {
				hashes[o["channel"].(string)] = o["sha256"]
				o["key"] = filepath.Dir(o["key"].(string)) + "/" + o["sha256"].(string) + ".opus"
			}
			energy := a["energy"].(map[string]any)["channels"].(map[string]any)
			energy["melody"], energy["vocals"] = energy["vocals"], energy["melody"]
			m.Artifacts, _ = json.Marshal(a)
			m.Provenance, _ = json.Marshal(p)
			payload, _ = json.Marshal(m)
		}
		state, store, _ := stemRevisionFixtureData(t, false)
		info, err := os.Stat(filepath.Join(dir, "source.wav"))
		if err != nil {
			t.Fatal(err)
		}
		state.key = m.SourceStorageKey
		state.size = info.Size()
		state.row.TrackID = m.TrackID
		state.owner = owner
		state.hash = m.SourceFileHash
		state.row.SourceStorageKey = state.key
		state.row.SourceFileHash = state.hash
		state.row.Generation = m.Generation
		state.row.PublishedManifestJSON = payload
		state.row.ArtifactsJSON = m.Artifacts
		state.row.ProvenanceJSON = m.Provenance
		if mode == "unavailable" || mode == "mixed" && side == "B" {
			state.row.Status = db.StemsStatusPending
		}
		if mode == "refused" {
			state.owned = false
		}
		store.sizes = map[string]int64{state.key: state.size}
		var a stems.Artifacts
		if err = json.Unmarshal(m.Artifacts, &a); err != nil {
			t.Fatal(err)
		}
		for _, o := range a.Objects {
			store.sizes[o.Key] = o.Bytes
			role := o.Channel
			if side == "A" && mode == "swapped" {
				if role == "vocals" {
					role = "melody"
				} else if role == "melody" {
					role = "vocals"
				}
			}
			files[o.Key] = filepath.Join(dir, role+".opus")
		}
		s := estimateStore{store, objects.URL}
		raw := sql.OpenDB(stemRevisionConnector{state: state, events: store.events})
		t.Cleanup(func() { _ = raw.Close() })
		raw.SetMaxOpenConns(1)
		repo := db.NewTrackStemsRepository(&db.DB{DB: raw})
		lib := &fakeStemsLibraryRepo{inLibrary: true}
		tr := &db.Track{ID: m.TrackID, StorageKey: sql.NullString{String: state.key, Valid: true}, FileSizeBytes: sql.NullInt64{Int64: state.size, Valid: true}, StoredSourceSHA256: state.hash}
		routers[m.TrackID] = NewRouterWithConfig(&RouterConfig{AuthHandlers: auth.NewHandlers(nil), AuthService: auth.NewService(nil, nil, stemsRouteTestSecret), StemsHandlers: NewStemsHandlers(repo, nil, &fakeStemsTrackRepo{track: tr, sourceHash: state.hash}, lib, s), PlaybackHandlers: NewPlaybackHandlers(&fakePlaybackTrackRepo{tracks: map[int64]*db.Track{m.TrackID: tr}}, lib, s)})
	}
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Connection", "close")
		var id int64
		if r.URL.Path == "/api/v1/playback/urls" && r.Method == "POST" {
			body, _ := io.ReadAll(io.LimitReader(r.Body, 4096))
			r.Body = io.NopCloser(bytes.NewReader(body))
			var req struct{ TrackIDs []int64 }
			if json.Unmarshal(body, &req) == nil && len(req.TrackIDs) == 1 {
				id = req.TrackIDs[0]
			}
		} else if r.Method == "GET" && (strings.HasSuffix(r.URL.Path, "/stems") || strings.HasSuffix(r.URL.Path, "/stems/observed-members")) {
			id, _ = strconv.ParseInt(strings.TrimSuffix(strings.TrimPrefix(strings.TrimSuffix(r.URL.Path, "/observed-members"), "/api/v1/tracks/"), "/stems"), 10, 64)
		}
		if router := routers[id]; router != nil {
			router.ServeHTTP(w, r)
		} else {
			http.NotFound(w, r)
		}
	}))
	defer api.Close()
	data, _ := json.Marshal(map[string]string{"api": api.URL + "/api/v1", "objects": objects.URL, "token": signedDJLineupToken(t, stemsRouteTestSecret, owner), "cert": string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: objects.Certificate().Raw}))})
	if err := os.WriteFile(handshake+".pending", data, 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(handshake+".pending", handshake); err != nil {
		t.Fatal(err)
	}
	_, _ = bufio.NewReader(os.Stdin).ReadString('\n')
}
