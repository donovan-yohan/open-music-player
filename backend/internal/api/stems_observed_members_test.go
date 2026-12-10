package api

import (
	"encoding/json"
	"fmt"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/stems"
)

func TestObservedStemMembers(t *testing.T) {
	for _, tc := range []string{
		"shared", "private", "unauthenticated", "unpinned-version", "unpinned-digest", "missing-version",
		"wrong-generation", "wrong-marker", "missing-marker", "missing-generation", "duplicate-marker", "missing-revision",
		"different-manifest", "different-member", "replaced-generation", "different-attempt", "retired-membership", "renewed-membership", "pending",
		"publication-during-stat", "membership-during-stat", "commit-refused",
	} {
		t.Run(tc, func(t *testing.T) {
			state, store, router, members := stemRevisionFixture(t, tc == "private")
			var m map[string]any
			if err := json.Unmarshal(state.row.PublishedManifestJSON, &m); err != nil {
				t.Fatal(err)
			}
			provider := map[string]any{"name": "audio-separator", "version": "0.47.0", "wheel_sha256": "756f3b620d78e581a117c6b6d96fe4f0eafc3432ab2824cb11532b4868bfd9a8"}
			switch tc {
			case "unpinned-version":
				provider["version"] = "unknown"
			case "unpinned-digest":
				provider["wheel_sha256"] = strings.Repeat("f", 64)
			case "missing-version":
				delete(provider, "version")
			}
			m["provenance"].(map[string]any)["inference_provider"] = provider
			state.row.PublishedManifestJSON, _ = json.Marshal(m)
			caller := state.owner
			rev := db.StoredPlaybackRevision(42, state.key, state.hash, state.size, state.privateOwner)
			const path = "/api/v1/tracks/42/stems"
			get := func(url string) *httptest.ResponseRecorder {
				rec := httptest.NewRecorder()
				router.ServeHTTP(rec, stemRevisionRequest(t, "GET", url, "", caller))
				return rec
			}
			disc := get(path + "?sourceRevision=" + rev)
			if disc.Code != 200 || len(store.signed) != 0 {
				t.Fatalf("discovery %d, signs %d", disc.Code, len(store.signed))
			}
			marker, _ := decodeStemsBody(t, disc)["publicationMarker"].(string)
			gen := fmt.Sprint(state.row.Generation)
			suffix := "?sourceRevision=" + rev + "&expectedGeneration=" + gen + "&publicationMarker=" + marker
			status, code := 409, "STEMS_PUBLICATION_CHANGED"
			switch tc {
			case "unauthenticated":
				caller = uuid.Nil
			case "unpinned-version", "unpinned-digest", "missing-version":
				code = "STEMS_MANIFEST_INVALID"
			case "wrong-generation":
				suffix = strings.Replace(suffix, "expectedGeneration="+gen, "expectedGeneration="+fmt.Sprint(state.row.Generation+1), 1)
			case "wrong-marker":
				suffix = "?sourceRevision=" + rev + "&expectedGeneration=" + gen + "&publicationMarker=" + strings.Repeat("0", 64)
			case "missing-marker":
				suffix = "?sourceRevision=" + rev + "&expectedGeneration=" + gen
				status, code = 400, "INVALID_REQUEST"
			case "missing-generation":
				suffix = "?sourceRevision=" + rev + "&publicationMarker=" + marker
				status, code = 400, "INVALID_REQUEST"
			case "missing-revision":
				suffix = "?expectedGeneration=" + gen + "&publicationMarker=" + marker
				status, code = 400, "INVALID_REQUEST"
			case "duplicate-marker":
				suffix += "&publicationMarker=" + marker
				status, code = 400, "INVALID_REQUEST"
			case "different-manifest":
				var m map[string]any
				if err := json.Unmarshal(state.row.PublishedManifestJSON, &m); err != nil {
					t.Fatal(err)
				}
				m["provenance"].(map[string]any)["producer_note"] = "replacement"
				state.row.PublishedManifestJSON, _ = json.Marshal(m)
			case "different-member":
				o := m["artifacts"].(map[string]any)["objects"].([]any)[0].(map[string]any)
				digest := strings.Repeat("c", 64)
				key := stems.MemberKey(42, state.row.StemModelVersion, state.hash, state.row.Generation, o["channel"].(string), digest)
				store.sizes[key] = store.sizes[o["key"].(string)]
				o["sha256"], o["key"] = digest, key
				state.row.PublishedManifestJSON, _ = json.Marshal(m)
			case "replaced-generation":
				// A valid ready replacement at the same original revision, not
				// a corrupt row which ordinary validation already refuses.
				state.row.Generation++
				m["generation"] = state.row.Generation
				for _, item := range m["artifacts"].(map[string]any)["objects"].([]any) {
					o := item.(map[string]any)
					key := stems.MemberKey(42, state.row.StemModelVersion, state.hash, state.row.Generation, o["channel"].(string), o["sha256"].(string))
					store.sizes[key] = store.sizes[o["key"].(string)]
					o["key"] = key
				}
				state.row.PublishedManifestJSON, _ = json.Marshal(m)
			case "different-attempt":
				state.row.AttemptID = "second-attempt"
			case "retired-membership":
				state.owned = false
				status, code = 404, "TRACK_NOT_FOUND"
			case "renewed-membership":
				state.membershipVersion++
			case "pending":
				state.row.Status = db.StemsStatusPending
				code = "STEMS_NOT_READY"
			case "commit-refused":
				state.commitErr = fmt.Errorf("refused")
				status, code = 503, "STEMS_REVISION_UNAVAILABLE"
			}
			url := path + "/observed-members" + suffix
			var rec *httptest.ResponseRecorder
			if tc == "membership-during-stat" || tc == "publication-during-stat" {
				store.holdEvent = "stat:" + members[len(members)-1].Key
				store.entered, store.release = make(chan struct{}), make(chan struct{})
				done := make(chan struct{})
				go func() { defer close(done); rec = get(url) }()
				t.Cleanup(func() {
					select {
					case <-store.release:
					default:
						close(store.release)
					}
					<-done
				})
				stemBudgetWait(t, store.entered, "last member Stat")
				if tc == "membership-during-stat" {
					state.owned = false
					state.membershipVersion++
				} else {
					state.row.AttemptID = "new-attempt"
					state.publicationVersion++
				}
				close(store.release)
				<-done
			} else {
				rec = get(url)
			}
			if tc == "shared" || tc == "private" {
				body := decodeStemsBody(t, rec)
				if !stems.ValidSHA256(marker) || rec.Code != 200 || body["publicationMarker"] != marker || len(store.signed) != len(members) {
					t.Fatalf("expected observed members, HTTP %d, signs %d", rec.Code, len(store.signed))
				}
				// Commit is the decision, not the first source/member Stat.
				events := store.events.snapshot()
				firstSign := -1
				for i, event := range events {
					if strings.HasPrefix(event, "sign:") {
						firstSign = i
						break
					}
				}
				if firstSign < 2 || events[firstSign-2] != "lock" || events[firstSign-1] != "commit" {
					t.Fatalf("mint before fence: %v", events)
				}
				return
			}
			for _, event := range store.events.snapshot() {
				if strings.HasPrefix(event, "sign:") {
					t.Fatalf("entered presigner on %s", tc)
				}
			}
			if len(store.signed) != 0 {
				t.Fatalf("minted %d member URLs for %s", len(store.signed), tc)
			}
			if tc == "unauthenticated" {
				if rec.Code != 401 {
					t.Fatalf("unauthenticated: %d", rec.Code)
				}
				return
			}
			requireStemRevisionRefusal(t, rec, status, code)
			if tc == "replaced-generation" || tc == "different-member" {
				current := decodeStemsBody(t, get(path+"?sourceRevision="+rev))
				fresh := get(fmt.Sprintf("%s/observed-members?sourceRevision=%s&expectedGeneration=%d&publicationMarker=%s", path, rev, state.row.Generation, current["publicationMarker"]))
				if fresh.Code != 200 || len(store.signed) != len(members) {
					t.Fatalf("replacement not usable: %d, signs %d", fresh.Code, len(store.signed))
				}
			}
		})
	}
}
