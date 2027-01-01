package preview

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestCaptureSong(t *testing.T) {
	shape, _ := newSongShape(31)
	raw := encodeSong(t, "31")
	c := &Catalog{active: make(chan struct{}, 1), song: func(ctx context.Context, key string, out *songWriter) error {
		deadline, ok := ctx.Deadline()
		if key != songKey || !ok || time.Until(deadline) > songTransferTimeout+acquisitionTimeout {
			t.Fatal("wrong key or unbounded capture")
		}
		out.begin(shape)
		for _, chunk := range [][]byte{raw[:19], raw[19:]} {
			if _, err := out.Write(chunk); err != nil {
				return err
			}
		}
		return nil
	}}
	data, err := c.CaptureSong(context.Background(), songKey)
	if err != nil || !bytes.Equal(data, append(shape.tag(), raw...)) {
		t.Fatalf("capture returned %d bytes, %v", len(data), err)
	}
	if frames := decodedFrames(t, songTool(t), data); frames != 31*48000 {
		t.Fatalf("decoded %d frames", frames)
	}
}

func TestCaptureSongRejectsIncompleteOutput(t *testing.T) {
	shape, _ := newSongShape(1)
	packet := make([]byte, songPacketBytes)
	copy(packet, songPacketHeader)
	raw := bytes.Repeat(packet, shape.packets)
	invalid := bytes.Clone(raw)
	invalid[3] |= 2 // Reserved emphasis, rejected by FullSongFrames.
	c := &Catalog{active: make(chan struct{}, 1), fetch: func(context.Context, string) ([]byte, error) {
		t.Fatal("excerpt fallback")
		return nil, nil
	}}
	for _, tc := range []struct {
		name string
		data []byte
		err  error
	}{
		{"no packets", nil, nil},
		{"missing packet", raw[songPacketBytes:], nil},
		{"partial packet", raw[:len(raw)-1], nil},
		{"extra packet", append(bytes.Clone(raw), packet...), nil},
		{"trailing byte", append(bytes.Clone(raw), 0), nil},
		{"wrong type", bytes.Repeat([]byte("x"), len(raw)), nil},
		{"invalid MP3", invalid, nil},
		{"excerpt only", nil, errSongLength},
		{"late failure", raw, errPreviewAcquisition},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c.song = func(_ context.Context, _ string, out *songWriter) error {
				out.begin(shape)
				_, _ = out.Write(tc.data)
				return tc.err
			}
			if data, err := c.CaptureSong(context.Background(), songKey); data != nil || err == nil || len(c.active) != 0 {
				t.Fatalf("returned %d bytes, %v, active %d", len(data), err, len(c.active))
			}
		})
	}
}

func TestCaptureSongAdmission(t *testing.T) {
	ctx := context.Background()
	c := &Catalog{active: make(chan struct{}, 1), song: func(context.Context, string, *songWriter) error {
		t.Fatal("unexpected acquisition")
		return nil
	}}
	for _, key := range []string{"https://youtu.be/abcdefghijk", songKey + "&si=tracking", "https://example.invalid/audio"} {
		if _, err := c.CaptureSong(ctx, key); !errors.Is(err, errPreviewSource) {
			t.Fatalf("key %q: %v", key, err)
		}
	}
	canceled, cancel := context.WithCancel(ctx)
	cancel()
	if _, err := c.CaptureSong(canceled, songKey); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
	c.active <- struct{}{}
	for _, catalog := range []*Catalog{nil, {}, c} {
		if _, err := catalog.CaptureSong(ctx, songKey); err == nil {
			t.Fatal("disabled or busy capture admitted")
		}
	}
}

func TestCaptureSongRequiresPublicDomainReceiptBeforeEncoder(t *testing.T) {
	bin := t.TempDir()
	audio := encodeSong(t, "31")
	file := func(name string, data []byte) string {
		t.Helper()
		path := filepath.Join(bin, name)
		if err := os.WriteFile(path, data, 0700); err != nil {
			t.Fatal(err)
		}
		return path
	}
	audioPath := file("signal", audio)
	for _, tc := range []struct {
		license, availability string
		allowed               bool
	}{
		{"", "public", false}, {"Standard YouTube License", "public", false},
		{"all-rights-reserved", "public", false}, {"Public Domain remix", "public", false},
		{"cc-zero", "", false}, {"cc-zero", "private", false}, {"cc-zero", "unlisted", false},
		{"cc-zero", "needs_auth", false}, {"cc-zero", "premium_only", false}, {"cc-zero", "subscriber_only", false},
		{"cc-zero", "public", true}, {"CC0 1.0", "public", true}, {"Public Domain", "public", true},
	} {
		t.Run(tc.license+"/"+tc.availability, func(t *testing.T) {
			marker := filepath.Join(t.TempDir(), "called")
			body := fmt.Sprintf(`echo '{"extractor_key":"Youtube","id":"abcdefghijk","webpage_url":"x","duration":31,"url":"https://r1.googlevideo.com/a","protocol":"https","license":%q,"availability":%q}'`, tc.license, tc.availability)
			adapter := ytdlpPreview{
				executable: file("yt-dlp", []byte("#!/bin/sh\n"+body+"\n")),
				ffmpeg:     file("ffmpeg", []byte("#!/bin/sh\ntouch '"+marker+"'\ncat '"+audioPath+"'\n")),
			}
			c := &Catalog{active: make(chan struct{}, 1), song: adapter.streamSong}
			data, err := c.CaptureSong(t.Context(), songKey)
			_, touched := os.Stat(marker)
			if tc.allowed {
				if err != nil || touched != nil || len(data) <= len(audio) {
					t.Fatalf("capture: %v, %v, %d", err, touched, len(data))
				}
			} else if !errors.Is(err, errPreviewSource) || !os.IsNotExist(touched) || len(data) != 0 {
				t.Fatalf("ineligible upload reached encoder: %v, %v, %d", err, touched, len(data))
			}
		})
	}
}
