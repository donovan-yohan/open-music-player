//go:build linux && slskd_offline

package slskd

import (
	"bytes"
	"compress/zlib"
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/catalog"
)

// Run only via scripts/test-slskd-offline. The daemon sees a private loopback
// server and a synthetic peer. No audio, external accounts or file transfers.
func TestOfflineDaemon(t *testing.T) {
	interfaces, err := net.Interfaces()
	if err != nil || len(interfaces) != 1 || interfaces[0].Flags&net.FlagLoopback == 0 || os.Getuid() != 10001 {
		t.Fatal("expected a non-root, network=none container")
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:22420")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	ready := make(chan struct{})
	done := make(chan error, 1)
	go func() { done <- serveMetadata(listener, ready) }()
	token := uuid.NewString()
	cmd := exec.CommandContext(ctx, "/slskd/slskd")
	cmd.Env = append(os.Environ(), "SLSKD_SLSK_ADDRESS=127.0.0.1", "SLSKD_SLSK_PORT=22420",
		"SLSKD_SLSK_USERNAME=localfixture", "SLSKD_SLSK_PASSWORD="+uuid.NewString(),
		"SLSKD_USERNAME=local-operator", "SLSKD_PASSWORD="+uuid.NewString(),
		"SLSKD_API_KEY=role=ReadOnly;cidr=127.0.0.1/32;"+token,
		"SLSKD_HTTP_IP_ADDRESS=127.0.0.1", "SLSKD_NO_HTTPS=true", "SLSKD_SLSK_NO_DNET=true",
		"SLSKD_NO_SHARE_SCAN=true", "SLSKD_NO_VERSION_CHECK=true", "SLSKD_NO_DISK_LOGGER=true")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { cancel(); _ = cmd.Wait() }()
	select {
	case err := <-done:
		t.Fatalf("fixture handshake: %v", err)
	case <-ctx.Done():
		t.Fatal("daemon did not connect")
	case <-ready:
	}
	const base = "http://127.0.0.1:5030"
	client, err := NewFromEnv(env("true", base, token))
	if err != nil {
		t.Fatal(err)
	}
	item := catalog.Record{Identity: catalog.Identity{Kind: catalog.Song, MBID: uuid.NewString(),
		Title: "Copper Sky", Artist: "Paper Planet", DurationMS: 183129}}
	for _, delayed := range []bool{false, true} {
		if delayed {
			time.Sleep(1100 * time.Millisecond) // admission interval between independent requests
		}
		got, partial, err := client.Search(ctx, item)
		want := Listing{Format: "flac", SizeBytes: 23177123, DurationMS: 183000, SampleRateHz: 44100, BitDepth: 16}
		if err != nil || len(got) != 1 || got[0] != want || partial != delayed {
			t.Fatalf("delayed=%v: listings=%+v, partial=%v, err=%v", delayed, got, partial, err)
		}
		req, _ := http.NewRequestWithContext(ctx, http.MethodGet, base+"/api/v0/searches", nil)
		req.Header.Set("X-API-Key", token)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		var searches []json.RawMessage
		err = json.NewDecoder(io.LimitReader(resp.Body, 4096)).Decode(&searches)
		resp.Body.Close()
		if resp.StatusCode != 200 || err != nil || searches == nil || len(searches) != 0 {
			t.Fatal("search left in daemon history")
		}
		t.Logf("delayed=%t: one exact candidate; other take and locked file excluded; search removed", delayed)
	}
}

// Only the messages needed for a login and two metadata replies. Do not
// follow addresses from the wire or implement any file request protocol.
func serveMetadata(listener net.Listener, ready chan struct{}) error {
	conn, err := listener.Accept()
	if err != nil {
		return err
	}
	defer conn.Close()
	opened := false
	searches := 0
	for {
		var length uint32
		if err := binary.Read(conn, binary.LittleEndian, &length); err != nil {
			return err
		}
		if length < 4 || length > 8192 {
			return fmt.Errorf("bad frame length")
		}
		data := make([]byte, length)
		if _, err := io.ReadFull(conn, data); err != nil {
			return err
		}
		code := binary.LittleEndian.Uint32(data)
		var reply string
		switch code {
		case 1:
			reply = "\x01" + frame("fixture") + "\x01\x00\x00\x7f" + frame("") + "\x00"
		case 2:
			if len(data) < 8 || binary.LittleEndian.Uint32(data[4:]) != 50300 {
				return fmt.Errorf("unexpected peer port")
			}
			continue
		case 35:
			if !opened {
				close(ready)
				opened = true
			}
			continue
		case 36:
			reply = string(data[4:]) + string(make([]byte, 20))
		case 92:
			reply = word(0)
		case 26:
			if len(data) < 12 || string(data[12:]) != "Paper Planet Copper Sky" || searches >= 2 {
				return fmt.Errorf("unexpected query")
			}
			if searches == 0 {
				time.Sleep(150 * time.Millisecond)
			} else {
				time.Sleep(3800 * time.Millisecond)
			}
			searches++
			peer, err := net.DialTimeout("tcp4", "127.0.0.1:50300", time.Second)
			if err != nil {
				return err
			}
			defer peer.Close()
			if _, err = io.WriteString(peer, metadataReply(string(data[4:8]))); err != nil {
				return err
			}
			continue
		default:
			continue
		}
		if _, err := io.WriteString(conn, frame(word(code)+reply)); err != nil {
			return err
		}
	}
}

func word(n uint32) string  { return string(binary.LittleEndian.AppendUint32(nil, n)) }
func frame(s string) string { return word(uint32(len(s))) + s }

func metadataReply(token string) string {
	name := frame("fixture-peer")
	file := func(label string, size uint32) string {
		return "\x01" + frame(label+".flac") + word(size) + word(0) + frame("flac") + word(3) + word(1) + word(183) + word(4) + word(44100) + word(5) + word(16)
	}
	var buf bytes.Buffer
	w := zlib.NewWriter(&buf)
	const title = "Paper Planet - Copper Sky"
	_, _ = io.WriteString(w, name+token+word(2)+file(title, 23177123)+file(title+" (Live)", 23919191)+"\x01"+word(500000)+word(0)+word(0)+word(1)+file(title, 17827273))
	_ = w.Close()
	return frame("\x01"+name+frame("P")+word(0)) + frame(word(9)+buf.String())
}
