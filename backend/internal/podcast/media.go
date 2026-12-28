package podcast

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"io"
	"mime"
	"net/http"
	"os"
	"strings"
)

const (
	maxAudio   = 2 << 30
	maxArtwork = 4 << 20
)

var (
	ErrMissing = errors.New("episode not found")
	ErrBusy    = errors.New("too many podcast transfers")
)

func (s *Service) episode(id string) *Episode {
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, f := range s.feeds {
		if f.show != nil {
			for i := range f.show.Episodes {
				if e := &f.show.Episodes[i]; e.ID == id {
					return e
				}
			}
		}
	}
	return nil
}

// Transfer holds one slot until the consumer finishes. Neither the search
// request nor the client chooses a URL. The RSS byte count is only a hint:
// insertions by the publisher can change the length of the actual download.
func (s *Service) Transfer(ctx context.Context, id string, artwork bool, send func(string, int64, io.Reader) error) error {
	if s == nil {
		return ErrMissing
	}
	e := s.episode(id)
	if e == nil || artwork && e.ArtworkURL == "" {
		return ErrMissing
	}
	url, kind, slots, maxSize := e.AudioURL, e.MediaType, s.transfers, int64(maxAudio)
	if artwork {
		url, kind, slots, maxSize = e.ArtworkURL, "image/*", s.images, maxArtwork
	}
	select {
	case slots <- struct{}{}:
		defer func() { <-slots }()
	default:
		return ErrBusy
	}
	res, err := get(ctx, s.client, url, kind, feedStamp{})
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.ContentLength == 0 || res.ContentLength > maxSize {
		return errFetch
	}
	if artwork {
		data, err := io.ReadAll(io.LimitReader(res.Body, maxArtwork+1))
		if err != nil || len(data) > maxArtwork {
			return errFetch
		}
		switch typ := http.DetectContentType(data); typ {
		case "image/png", "image/jpeg", "image/webp", "image/gif":
			return send(typ, int64(len(data)), bytes.NewReader(data))
		default:
			return errFetch
		}
	}
	body := bufio.NewReader(res.Body)
	header, err := body.Peek(12)
	typ, _, _ := mime.ParseMediaType(res.Header.Get("Content-Type"))
	if err != nil || !audioHeader(kind, header) || (typ != "application/octet-stream" && !strings.HasPrefix(typ, "audio/")) {
		return errFetch
	}
	if res.ContentLength > 0 {
		return send(kind, res.ContentLength, body)
	}
	// A completed, length-delimited response lets clients distinguish a
	// truncated transfer from EOF. Only chunked publishers need a disk spool.
	file, err := os.CreateTemp("", "soundq-episode-*")
	if err != nil {
		return errFetch
	}
	defer os.Remove(file.Name())
	defer file.Close()
	n, err := io.Copy(file, io.LimitReader(body, maxSize+1))
	if err != nil || n > maxSize || ctx.Err() != nil {
		return errFetch
	}
	return send(kind, n, io.NewSectionReader(file, 0, n))
}

func audioHeader(kind string, b []byte) bool {
	switch kind {
	case "audio/mpeg":
		return string(b[:3]) == "ID3" || b[0] == 0xff && b[1]&0xe0 == 0xe0
	case "audio/mp4":
		return string(b[4:8]) == "ftyp"
	case "audio/ogg":
		return string(b[:4]) == "OggS"
	}
	return false
}
