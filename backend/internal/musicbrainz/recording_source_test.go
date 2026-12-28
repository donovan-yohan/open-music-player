package musicbrainz

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/google/uuid"
)

const fixtureRecordingID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
const soundCloudRecording = "https://soundcloud.com/fixture/exact-track"

func sourceRelation(link string) string {
	return fmt.Sprintf(`{"type":"free streaming","type-id":"7e41ef12-a124-4324-afdb-fdbae687a89c","target-type":"url","direction":"forward","attributes":[],"ended":false,"url":{"resource":%q}}`, link)
}

func sourceRecording(relations ...string) string {
	return `{"id":"` + fixtureRecordingID + `","video":false,"relations":[` + strings.Join(relations, ",") + `]}`
}

func TestRecordingSourceSelectsOnlyUniqueDirectAudio(t *testing.T) {
	qualified := sourceRelation(soundCloudRecording)
	for _, tc := range []struct {
		name, body, want string
		unavailable      bool
	}{
		{"exact SoundCloud track", sourceRecording(qualified), soundCloudRecording, false},
		{"canonical duplicates", sourceRecording(sourceRelation("http://www.soundcloud.com/fixture/exact-track?utm_source=test"), qualified), soundCloudRecording, false},
		{"YouTube Music on audio recording", sourceRecording(sourceRelation("https://music.youtube.com/watch?v=Fixture1234")), "https://www.youtube.com/watch?v=Fixture1234", false},
		{"distinct qualified links", sourceRecording(qualified, sourceRelation("https://soundcloud.com/fixture/other-track")), "", false},
		{"distinct links across providers", sourceRecording(sourceRelation("https://music.youtube.com/watch?v=Fixture1234"), qualified), "", false},
		{"ignored link does not make ambiguity", sourceRecording(sourceRelation("https://www.youtube.com/watch?v=Fixture1234"), qualified), soundCloudRecording, false},
		{"no URL relations", sourceRecording(), "", false},
		{"missing URL relations", `{"id":"` + fixtureRecordingID + `","video":false}`, "", true},
		{"null URL relations", `{"id":"` + fixtureRecordingID + `","video":false,"relations":null}`, "", true},
		{"unqualified generic relationship", sourceRecording(strings.Replace(qualified, "7e41ef12-a124-4324-afdb-fdbae687a89c", "08445ccf-7b99-4438-9f9a-fb9ac18099ee", 1)), "", false},
		{"backward relationship", sourceRecording(strings.Replace(qualified, `"forward"`, `"backward"`, 1)), "", false},
		{"ended relationship", sourceRecording(strings.Replace(qualified, `"ended":false`, `"ended":true`, 1)), "", false},
		{"video relationship", sourceRecording(strings.Replace(sourceRelation("https://music.youtube.com/watch?v=Fixture1234"), `"attributes":[]`, `"attributes":["video"]`, 1)), "", false},
		{"video recording", strings.Replace(sourceRecording(qualified), `"video":false`, `"video":true`, 1), "", false},
		{"no audio evidence", strings.Replace(sourceRecording(qualified), `"video":false,`, "", 1), "", false},
		{"related cover/remix not direct", sourceRecording(`{"type":"remix","target-type":"recording","recording":` + sourceRecording(qualified) + `}`), "", false},
		{"mismatched ID even with a source", strings.Replace(sourceRecording(qualified), fixtureRecordingID, "cccccccc-cccc-4ccc-8ccc-cccccccccccc", 1), "", true},
		{"noncanonical upstream ID", strings.Replace(sourceRecording(qualified), fixtureRecordingID, strings.ToUpper(fixtureRecordingID), 1), "", true},
		{"missing upstream ID", strings.Replace(sourceRecording(qualified), `"id":"`+fixtureRecordingID+`",`, "", 1), "", true},
		{"malformed metadata", sourceRecording(qualified) + ` trailing`, "", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got, err := selectRecordingSource([]byte(tc.body), fixtureRecordingID)
			if (err != nil) != tc.unavailable || (got == nil) != tc.unavailable ||
				got != nil && ((got.URL == nil) != (tc.want == "") || got.URL != nil && *got.URL != tc.want) {
				t.Fatalf("source=%v, error=%v, want %q (unavailable=%v)", got, err, tc.want, tc.unavailable)
			}
		})
	}
}

func TestRecordingSourceRejectsNonTrackURLShapes(t *testing.T) {
	for _, link := range []string{
		"https://music.example.invalid/direct-track",
		"https://soundcloud.com/fixture",
		"https://soundcloud.com/fixture/likes",
		"https://soundcloud.com/fixture/popular-tracks",
		"https://soundcloud.com/search/sounds",
		"https://soundcloud.com/pages/privacy",
		"https://soundcloud.com/fixture/" + strings.Repeat("a", 2048),
		"https://soundcloud.com/fixture/sets/playlist",
		"https://soundcloud.com/fixture/exact-track/s-private",
		"https://soundcloud.com/fixture/exact-track?secret_token=private",
		"https://on.soundcloud.com/fixture",
		"https://soundcloud.com.evil.invalid/fixture/exact-track",
		"https://fixture@soundcloud.com/fixture/exact-track",
		"https://www.youtube.com/watch?v=Fixture1234",
		"https://youtu.be/Fixture1234",
		"https://music.youtube.com/playlist?list=PLfixture",
		"https://music.youtube.com/watch?v=Fixture1234&list=PLfixture",
		"https://music.youtube.com/watch?v=Fixture1234&v=Different12",
		"https://music.youtube.com/watch-extra?v=Fixture1234",
		"https://music.youtube.com/watch?v=Fixture1234%2Fextra",
		"https://music.youtube.com/watch?v=wronglength01",
	} {
		t.Run(link[:min(len(link), 96)], func(t *testing.T) {
			got, err := selectRecordingSource([]byte(sourceRecording(sourceRelation(link))), fixtureRecordingID)
			if err != nil || got == nil || got.URL != nil || len(got.URLs) != 0 {
				t.Fatalf("non-track URL accepted: %v, %v", got, err)
			}
		})
	}
}

func TestRecordingSourceReturnsDistinctDirectLinksWithoutChoosingOne(t *testing.T) {
	const music = "https://music.youtube.com/watch?v=Fixture1234"
	const watch = "https://www.youtube.com/watch?v=Fixture1234"
	qualified := sourceRelation(soundCloudRecording)
	links := []string{sourceRelation(music), sourceRelation(music + "&utm_source=test"),
		sourceRelation("https://www.youtube.com/watch?v=Unlinked123"),
		strings.Replace(qualified, `"ended":false`, `"ended":true`, 1),
		sourceRelation("https://soundcloud.com/fixture/other-track"), qualified}
	for i := range 40 {
		links = append(links, sourceRelation(fmt.Sprintf("https://soundcloud.com/fixture/track-%d", i)))
	}
	for _, tc := range []struct {
		name string
		body string
		want []string
	}{
		{"deduplicated", sourceRecording(links[:4]...), []string{watch}},
		{"ambiguous", sourceRecording(links[:6]...), []string{watch, "https://soundcloud.com/fixture/other-track", soundCloudRecording}},
		{"bounded", sourceRecording(links...), nil},
		{"no audio evidence", strings.Replace(sourceRecording(links...), `"video":false`, `"video":null`, 1), []string{}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			isolateFixtureBudgets(t)
			body := strings.TrimSuffix(tc.body, "}") + `,"disambiguation":" live ","title":"Fixture","artist-credit":[{"name":"Singer"}],"length":184000}`
			calls := 0
			c := NewClientWithTransport(nil, fixtureTransport(func(*http.Request) (*http.Response, error) {
				calls++
				return fixtureResponse(http.StatusOK, body), nil
			}))
			got, err := c.GetRecordingSource(t.Context(), uuid.MustParse(fixtureRecordingID))
			if err != nil || got == nil || calls != 1 || got.Title != "Fixture" || got.Version != "live" || !slices.Equal(got.Artists, []string{"Singer"}) || got.LengthMs != 184000 {
				t.Fatalf("facts=%+v err=%v calls=%d", got, err, calls)
			}
			if tc.want == nil {
				if len(got.URLs) != 32 || got.URLs[0] != watch || got.URLs[31] != "https://soundcloud.com/fixture/track-28" {
					t.Fatalf("unexpected bounded links: %v", got.URLs)
				}
			} else if !slices.Equal(got.URLs, tc.want) {
				t.Fatalf("links=%v want=%v", got.URLs, tc.want)
			}
			if len(tc.want) == 1 && (got.URL == nil || *got.URL != watch) || len(tc.want) != 1 && got.URL != nil {
				t.Fatalf("legacy URL=%v for links=%v", got.URL, got.URLs)
			}
		})
	}
}

func TestRecordingSourceStreamingIsOnlyForExplicitOpening(t *testing.T) {
	const streamingID = "b5f3058a-666c-406f-aafb-f9249fc7b122"
	const music = "https://music.youtube.com/watch?v=Fixture1234"
	const watch = "https://www.youtube.com/watch?v=Fixture1234"
	streaming := func(link string) string {
		return strings.NewReplacer("free streaming", "streaming", "7e41ef12-a124-4324-afdb-fdbae687a89c", streamingID).Replace(sourceRelation(link))
	}
	other := sourceRelation(soundCloudRecording)
	const prefix = "http://soundcloud.com/fixture/"
	expands := sourceRelation(prefix + strings.Repeat("a", 2048-len(prefix)))
	for _, tc := range []struct {
		name, body, legacy string
		links              []string
	}{
		{"streaming alone", sourceRecording(streaming(music)), "", []string{watch}},
		{"same link also free", sourceRecording(streaming(music), sourceRelation(music)), watch, []string{watch}},
		{"only free counts for legacy", sourceRecording(streaming(music), other), soundCloudRecording, []string{watch, soundCloudRecording}},
		{"HTTPS expansion cannot hide legacy ambiguity", sourceRecording(expands, other), "", []string{soundCloudRecording}},
		{"two free links remain ambiguous", sourceRecording(streaming(music), other, sourceRelation(music)), "", []string{watch, soundCloudRecording}},
		{"wrong relation with same name", sourceRecording(strings.Replace(streaming(music), streamingID, "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", 1)), "", nil},
		{"wrong direction", sourceRecording(strings.Replace(streaming(music), `"forward"`, `"backward"`, 1)), "", nil},
		{"ended", sourceRecording(strings.Replace(streaming(music), `"ended":false`, `"ended":true`, 1)), "", nil},
		{"video attribute", sourceRecording(strings.Replace(streaming(music), `"attributes":[]`, `"attributes":["video"]`, 1)), "", nil},
		{"video recording", strings.Replace(sourceRecording(streaming(music)), `"video":false`, `"video":true`, 1), "", nil},
		{"generic video", sourceRecording(streaming(watch)), "", nil},
		{"private track", sourceRecording(streaming(soundCloudRecording + "?secret_token=synthetic")), "", nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			isolateFixtureBudgets(t)
			c := NewClientWithTransport(nil, fixtureTransport(func(*http.Request) (*http.Response, error) {
				return fixtureResponse(http.StatusOK, tc.body), nil
			}))
			got, err := c.GetRecordingSource(t.Context(), uuid.MustParse(fixtureRecordingID))
			if err != nil || got == nil || !slices.Equal(got.URLs, tc.links) || (got.URL == nil) != (tc.legacy == "") || got.URL != nil && *got.URL != tc.legacy {
				t.Fatalf("got %+v, %v; want links=%v legacy=%q", got, err, tc.links, tc.legacy)
			}
		})
	}
	var many []string
	for i := range 32 {
		many = append(many, streaming(fmt.Sprintf("https://soundcloud.com/fixture/stream-%d", i)))
	}
	for _, end := range [][]string{{other}, {other, sourceRelation(music)}} {
		got, err := selectRecordingSource([]byte(sourceRecording(append(many, end...)...)), fixtureRecordingID)
		if err != nil || len(got.URLs) != 32 || len(end) == 1 && (got.URL == nil || *got.URL != soundCloudRecording) || len(end) == 2 && got.URL != nil {
			t.Fatalf("plural cap affected legacy selection: %+v, %v", got, err)
		}
	}
}

func TestRecordingSourceUsesBoundedSharedClient(t *testing.T) {
	isolateFixtureBudgets(t)
	ctx := context.Background()
	store := fixturePublicCache(t)
	c := NewClient(store)
	id := uuid.MustParse(fixtureRecordingID)
	// This existing metadata cache key is not exact relationship evidence.
	if err := store.Set(ctx, "mb:recording:"+fixtureRecordingID, `{"id":"`+fixtureRecordingID+`"}`, time.Minute); err != nil {
		t.Fatal(err)
	}
	calls := 0
	c.httpClient.Transport = fixtureTransport(func(r *http.Request) (*http.Response, error) {
		calls++
		if r.URL.String() != baseURL+"/recording/"+fixtureRecordingID+"?fmt=json&inc=url-rels+artist-credits" || r.Header.Get("User-Agent") != userAgent {
			return nil, fmt.Errorf("unexpected provider request: %s", r.URL)
		}
		deadline, ok := r.Context().Deadline()
		if !ok || time.Until(deadline) > recordingSourceTimeout {
			return nil, fmt.Errorf("missing recording lookup deadline")
		}
		return fixtureResponse(http.StatusOK, sourceRecording(sourceRelation(soundCloudRecording))), nil
	})
	for i := 1; i <= 2; i++ {
		got, err := c.GetRecordingSource(ctx, id)
		if err != nil || got == nil || got.URL == nil || *got.URL != soundCloudRecording || calls != i {
			t.Fatalf("exact lookup: %v, %v, calls=%d, want %d", got, err, calls, i)
		}
	}
	canceled, cancel := context.WithCancel(ctx)
	cancel()
	if _, err := c.GetRecordingSource(canceled, id); !errors.Is(err, context.Canceled) || calls != 2 {
		t.Fatalf("canceled read: %v, calls=%d", err, calls)
	}
}

func TestRecordingSourceBypassesStalledCache(t *testing.T) {
	for _, command := range []string{"get", "set"} {
		t.Run(command, func(t *testing.T) {
			isolateFixtureBudgets(t)
			var touched atomic.Bool
			release := make(chan struct{})
			store := fixturePublicCacheWithCommand(t, func(got string) {
				if got == command {
					touched.Store(true)
					<-release
				}
			})
			c := NewClient(store)
			c.httpClient.Transport = fixtureTransport(func(*http.Request) (*http.Response, error) {
				return fixtureResponse(http.StatusOK, sourceRecording(sourceRelation(soundCloudRecording))), nil
			})
			ctx, cancel := context.WithTimeout(context.Background(), time.Second)
			defer cancel()
			type result struct {
				source *RecordingSource
				err    error
			}
			done := make(chan result, 1)
			go func() {
				source, err := c.GetRecordingSource(ctx, uuid.MustParse(fixtureRecordingID))
				done <- result{source, err}
			}()
			select {
			case r := <-done:
				close(release)
				if r.err != nil || r.source == nil || r.source.URL == nil || *r.source.URL != soundCloudRecording || touched.Load() {
					t.Fatalf("lookup depended on cache %s: source=%v err=%v entered=%v", command, r.source, r.err, touched.Load())
				}
			case <-ctx.Done():
				close(release)
				<-done
				t.Fatalf("lookup failed to finish with cache %s held: entered=%v", command, touched.Load())
			}
		})
	}
}

func TestRecordingSourceRejectsUnboundedOrRedirectedLookup(t *testing.T) {
	id := uuid.MustParse(fixtureRecordingID)
	for _, tc := range []struct {
		name     string
		response func() *http.Response
		calls    int
	}{
		{"oversized body with valid prefix", func() *http.Response {
			body := sourceRecording(sourceRelation(soundCloudRecording))
			return fixtureResponse(http.StatusOK, body+strings.Repeat(" ", recordingSourceMaxBytes+1-len(body)))
		}, 1},
		{"redirect to another recording", func() *http.Response {
			r := fixtureResponse(http.StatusMovedPermanently, "")
			r.Header.Set("Location", "/ws/2/recording/bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb?fmt=json&inc=url-rels+artist-credits")
			return r
		}, 1},
		{"redirect to relationship host", func() *http.Response {
			r := fixtureResponse(http.StatusFound, "")
			r.Header.Set("Location", soundCloudRecording)
			return r
		}, 1},
		{"retryable provider failure", func() *http.Response { return fixtureResponse(http.StatusServiceUnavailable, "not public") }, 2},
	} {
		t.Run(tc.name, func(t *testing.T) {
			withFixtureClock(t, func(t *testing.T) {
				c := NewClient(nil)
				calls := 0
				c.httpClient.Transport = fixtureTransport(func(r *http.Request) (*http.Response, error) {
					calls++
					if calls > tc.calls {
						return nil, fmt.Errorf("unexpected followup: %s", r.URL)
					}
					return tc.response(), nil
				})
				got, err := c.GetRecordingSource(context.Background(), id)
				if got != nil || err == nil || calls != tc.calls {
					t.Fatalf("bounded lookup source=%v, error=%v, calls=%d", got, err, calls)
				}
			})
		})
	}
}

func TestRecordingSourceRecoversFromOneBusyResponse(t *testing.T) {
	withFixtureClock(t, func(t *testing.T) {
		c := NewClient(nil)
		calls := 0
		c.httpClient.Transport = fixtureTransport(func(*http.Request) (*http.Response, error) {
			if calls++; calls == 1 {
				return fixtureResponse(http.StatusServiceUnavailable, "busy"), nil
			}
			return fixtureResponse(http.StatusOK, sourceRecording(sourceRelation(soundCloudRecording))), nil
		})
		got, err := c.GetRecordingSource(context.Background(), uuid.MustParse(fixtureRecordingID))
		if err != nil || got == nil || got.URL == nil || *got.URL != soundCloudRecording || calls != 2 {
			t.Fatalf("source=%+v err=%v calls=%d", got, err, calls)
		}
	})
}
