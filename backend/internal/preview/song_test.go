package preview

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/openmusicplayer/backend/internal/validators"
)

const songKey = "https://www.youtube.com/watch?v=abcdefghijk"

func postSong(t *testing.T, url, key, length string) *http.Response {
	t.Helper()
	r, err := http.NewRequestWithContext(context.Background(), http.MethodPost, url, strings.NewReader(`{"url":"`+key+`"}`))
	if err != nil {
		t.Fatal(err)
	}
	if length != "" {
		r.Header.Set(LengthHeader, length)
	}
	reply, err := (&http.Client{Timeout: 20 * time.Second}).Do(r)
	if err != nil {
		t.Fatal(err)
	}
	return reply
}

func songTool(t *testing.T) string {
	t.Helper()
	tool, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Skip("ffmpeg is not installed")
	}
	return tool
}

func encodeSong(t *testing.T, seconds string) []byte {
	t.Helper()
	data, err := exec.Command(songTool(t), "-v", "error", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=44100:duration="+seconds,
		"-ar", "48000", "-ac", "2", "-c:a", "libmp3lame", "-b:a", "128k", "-write_xing", "0", "-id3v2_version", "0", "-f", "mp3", "pipe:1").Output()
	if err != nil {
		t.Fatal(err)
	}
	return data
}

// decodedFrames honors the Info tag's delay and padding, as the players do.
func decodedFrames(t *testing.T, tool string, data []byte) int {
	t.Helper()
	// FFmpeg honors the end trim only on seekable input.
	file := filepath.Join(t.TempDir(), "song.mp3")
	if err := os.WriteFile(file, data, 0600); err != nil {
		t.Fatal(err)
	}
	pcm, err := exec.Command(tool, "-v", "error", "-xerror", "-i", file, "-f", "s16le", "pipe:1").Output()
	if err != nil {
		t.Fatal(err)
	}
	return len(pcm) / 4
}

func TestSongShapeMatchesTheEncoder(t *testing.T) {
	for _, tc := range []struct {
		text    string
		seconds float64
	}{{"0.3", 0.3}, {"3", 3}, {"10.5", 10.5}, {"61.237", 61.237}} {
		shape, ok := newSongShape(tc.seconds)
		data := encodeSong(t, tc.text)
		if !ok || len(data) != shape.packets*songPacketBytes || shape.padding < songDecoderDelay {
			t.Fatalf("%s s: %d encoded bytes, shape %+v", tc.text, len(data), shape)
		}
		whole := append(shape.tag(), data...)
		if got := decodedFrames(t, songTool(t), whole); got != shape.frames {
			t.Fatalf("%s s decoded %d frames, want %d", tc.text, got, shape.frames)
		}
		if tc.seconds <= maxSeconds {
			if got := mp3Frames(whole, onDemandRate); got != shape.frames {
				t.Fatalf("%s s envelope reports %d frames, want %d", tc.text, got, shape.frames)
			}
		}
	}
	for _, seconds := range []float64{0, -1, songMaxSeconds + 0.001} {
		if _, ok := newSongShape(seconds); ok {
			t.Fatalf("accepted %v seconds", seconds)
		}
	}
}

func TestSongResponses(t *testing.T) {
	audio := encodeSong(t, "10.5")
	full, _ := newSongShape(10.5)
	clip := append(full.tag(), audio...)
	serve := func(song func(context.Context, string, *songWriter) error) *httptest.Server {
		s := httptest.NewServer(&Catalog{active: make(chan struct{}, maxConcurrent), song: song, fetch: func(context.Context, string) ([]byte, error) {
			return clip, nil
		}})
		t.Cleanup(s.Close)
		return s
	}
	write := func(seconds float64, chunks ...[]byte) func(context.Context, string, *songWriter) error {
		return func(_ context.Context, _ string, out *songWriter) error {
			shape, ok := newSongShape(seconds)
			if !ok {
				return errSongLength
			}
			out.begin(shape)
			for _, chunk := range chunks {
				if _, err := out.Write(chunk); err != nil {
					return err
				}
			}
			return nil
		}
	}
	body := func(reply *http.Response) ([]byte, error) {
		defer reply.Body.Close()
		return io.ReadAll(reply.Body)
	}

	t.Run("odd pipe boundaries", func(t *testing.T) {
		got, err := body(postSong(t, serve(write(10.5, audio[:7], audio[7:5000], audio[5000:])).URL, songKey, lengthFull))
		if err != nil || !bytes.Equal(got, clip) {
			t.Fatalf("got %d bytes, %v", len(got), err)
		}
	})
	t.Run("slightly short source ends in silence", func(t *testing.T) {
		shape, _ := newSongShape(11.5)
		got, err := body(postSong(t, serve(write(11.5, audio)).URL, songKey, lengthFull))
		if err != nil || len(got) != shape.bytes() || decodedFrames(t, songTool(t), got) != shape.frames {
			t.Fatalf("got %d bytes of %d, %v", len(got), shape.bytes(), err)
		}
	})
	t.Run("truncated source is not a complete song", func(t *testing.T) {
		if got, err := body(postSong(t, serve(write(60, audio)).URL, songKey, lengthFull)); !errors.Is(err, io.ErrUnexpectedEOF) {
			t.Fatalf("got %d bytes, %v", len(got), err)
		}
	})
	t.Run("failed encoder is not a complete song", func(t *testing.T) {
		song := func(ctx context.Context, key string, out *songWriter) error {
			// Close enough to the end that a successful encoder would be padded.
			_ = write(10.5, audio[:len(audio)-10*songPacketBytes])(ctx, key, out)
			return errPreviewAcquisition
		}
		if got, err := body(postSong(t, serve(song).URL, songKey, lengthFull)); !errors.Is(err, io.ErrUnexpectedEOF) {
			t.Fatalf("got %d bytes, %v", len(got), err)
		}
	})
	t.Run("a skipped segment stops the encoder", func(t *testing.T) {
		for _, log := range [][]string{
			{"[hls] Segment 7 of playlist 0 failed too many ", "times, skipping\n"},
			{"[https] Stream ends prematurely at 26038, should be 52076\n"},
		} {
			ctx, cancel := context.WithCancel(context.Background())
			gaps := mediaLog{gap: cancel}
			// Recovered on a second try, so nothing is missing.
			_, _ = gaps.Write([]byte("[hls] keepalive request failed, retrying with new connection\n[hls] Failed to open segment 7 of playlist 0\n"))
			if ctx.Err() != nil {
				t.Fatal("a retried segment ended the song")
			}
			for _, part := range log {
				_, _ = gaps.Write([]byte(part))
			}
			if ctx.Err() == nil {
				t.Fatalf("missed %q", log)
			}
		}
	})
	t.Run("nothing playable", func(t *testing.T) {
		reply := postSong(t, serve(func(context.Context, string, *songWriter) error { return errPreviewAcquisition }).URL, songKey, lengthFull)
		if _, err := body(reply); err != nil || reply.StatusCode != http.StatusNotFound {
			t.Fatalf("status %d, %v", reply.StatusCode, err)
		}
	})
	t.Run("wrong encoder format", func(t *testing.T) {
		reply := postSong(t, serve(write(10.5, make([]byte, 4096))).URL, songKey, lengthFull)
		if _, err := body(reply); err != nil || reply.StatusCode != http.StatusNotFound {
			t.Fatalf("status %d, %v", reply.StatusCode, err)
		}
	})
	t.Run("long source keeps its excerpt", func(t *testing.T) {
		got, err := body(postSong(t, serve(write(3600)).URL, songKey, lengthFull))
		if err != nil || !bytes.Equal(got, clip) {
			t.Fatalf("got %d bytes, %v", len(got), err)
		}
	})
	t.Run("older clients never reach the song path", func(t *testing.T) {
		for _, length := range []string{"", "FULL", "all"} {
			got, err := body(postSong(t, serve(func(context.Context, string, *songWriter) error {
				t.Error("song path used")
				return errPreviewAcquisition
			}).URL, songKey, length))
			if err != nil || !bytes.Equal(got, clip) {
				t.Fatalf("%q: got %d bytes, %v", length, len(got), err)
			}
		}
	})
	t.Run("a closed player stops the encoder", func(t *testing.T) {
		stopped := make(chan struct{})
		s := serve(func(ctx context.Context, _ string, out *songWriter) error {
			defer close(stopped)
			shape, _ := newSongShape(60)
			out.begin(shape)
			_, _ = out.Write(audio)
			<-ctx.Done()
			return ctx.Err()
		})
		reply := postSong(t, s.URL, songKey, lengthFull)
		reply.Body.Close()
		select {
		case <-stopped:
		case <-time.After(5 * time.Second):
			t.Fatal("encoder outlived its listener")
		}
	})
}

// YouTube refuses some links outright; only a new link helps.
func TestRefusedLinksAreReplaced(t *testing.T) {
	shape, _ := newSongShape(10.5)
	audio := bytes.Repeat(append(append([]byte{}, songPacketHeader...), make([]byte, songPacketBytes-4)...), shape.packets)
	for _, tc := range []struct {
		name, message  string
		failures, asks int
		status         int
		early          int // Bytes sent before the failure.
	}{
		{"works at once", "HTTP error 403 Forbidden", 0, 1, 200, 0},
		{"third link works", "HTTP error 403 Forbidden", 2, 3, 200, 0},
		{"part of a packet is dropped", "HTTP error 403 Forbidden", 1, 2, 200, 100},
		{"every link refused", "HTTP error 403 Forbidden", 9, 3, 404, 0},
		{"other failures are final", "HTTP error 410 Gone", 9, 1, 404, 0},
		// Another attempt here would splice two starts of the song together.
		{"audio already sent", "HTTP error 403 Forbidden", 1, 1, 200, len(audio) / 2},
	} {
		t.Run(tc.name, func(t *testing.T) {
			root, bin := t.TempDir(), t.TempDir()
			t.Setenv("TMPDIR", root)
			script := func(name, body string) string {
				path := filepath.Join(bin, name)
				if err := os.WriteFile(path, []byte("#!/bin/sh\n"+body), 0700); err != nil {
					t.Fatal(err)
				}
				return path
			}
			if err := os.WriteFile(filepath.Join(bin, "audio"), audio, 0600); err != nil {
				t.Fatal(err)
			}
			asks := filepath.Join(bin, "asks")
			adapter := ytdlpPreview{
				executable: script("yt-dlp", "echo x >> '"+asks+"'\n"+`echo '{"extractor_key":"Youtube","id":"abcdefghijk","webpage_url":"x","duration":10.5,"url":"https://r1.googlevideo.com/a","protocol":"https"}'`+"\n"),
				ffmpeg:     script("ffmpeg", "if [ $(wc -l < '"+asks+"') -le "+strconv.Itoa(tc.failures)+" ]; then head -c "+strconv.Itoa(tc.early)+" '"+filepath.Join(bin, "audio")+"'; echo '[https @ 0x1] "+tc.message+"' >&2; exit 8; fi\ncat '"+filepath.Join(bin, "audio")+"'\n"),
			}
			s := httptest.NewServer(&Catalog{active: make(chan struct{}, 1), fetch: adapter.fetch, song: adapter.streamSong})
			defer s.Close()
			reply := postSong(t, s.URL, songKey, lengthFull)
			defer reply.Body.Close()
			body, err := io.ReadAll(reply.Body)
			cut := tc.early >= songPacketBytes
			if errors.Is(err, io.ErrUnexpectedEOF) != cut || !cut && err != nil || reply.StatusCode != tc.status || tc.status == 200 && !cut && len(body) != shape.bytes() {
				t.Fatalf("HTTP %d, %d bytes, %v", reply.StatusCode, len(body), err)
			}
			if asked, _ := os.ReadFile(asks); len(asked) != 2*tc.asks {
				t.Fatalf("asked for %d links, want %d", len(asked)/2, tc.asks)
			}
			s.Close() // Waits for the handler, which cleans up after the last byte.
			assertNoPreviewWork(t, root)
		})
	}
}

func TestSongTargetKeepsTheExactSource(t *testing.T) {
	selection := previewSelection(parseSource(songKey), validators.SourceYouTube)
	target := func(id, media, protocol string) (songTarget, error) {
		return selection.songTarget([]byte(`{"extractor_key":"Youtube","id":"`+id+`","webpage_url":"`+songKey+`","duration":215,"url":"`+media+`","protocol":"`+protocol+`"}`), validators.SourceYouTube)
	}
	got, err := target("abcdefghijk", "https://r1.googlevideo.com/videoplayback?dur=215.321", "https")
	if err != nil || got.Duration != 215.321 {
		t.Fatalf("exact duration: %+v, %v", got, err)
	}
	if got, err = target("abcdefghijk", "https://r1.googlevideo.com/videoplayback?dur=9", "https"); err != nil || got.Duration != 215 {
		t.Fatalf("implausible duration: %+v, %v", got, err)
	}
	for _, bad := range [][3]string{
		{"otherotherx", "https://r1.googlevideo.com/a", "https"},
		{"abcdefghijk", "https://www.youtube.com/a", "https"},
		{"abcdefghijk", "https://r1.googlevideo.com.example.com/a", "https"},
		{"abcdefghijk", "http://r1.googlevideo.com/a", "http"},
		{"abcdefghijk", "https://r1.googlevideo.com/a", "rtmp"},
	} {
		if _, err := target(bad[0], bad[1], bad[2]); err == nil {
			t.Fatalf("accepted %v", bad)
		}
	}
}
