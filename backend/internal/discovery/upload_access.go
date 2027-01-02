package discovery

import (
	"context"
	"errors"
	"net/url"
	"os/exec"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/openmusicplayer/backend/internal/download"
	"github.com/openmusicplayer/backend/internal/preview"
)

// One read takes well under a second. A stuck one must not use up the search.
const uploadReadTimeout = 3 * time.Second

// UploadAccess says whether one upload can be downloaded.
type UploadAccess int

const (
	AccessUnknown   UploadAccess = iota // No answer in time. A listener may try it; the server never picks it.
	AccessOpen                          // It can be downloaded.
	AccessProtected                     // The provider copy-protects it.
)

// UploadAccess reads a SoundCloud upload to find out. Most official ones are
// protected, and search results do not say so. YouTube uploads count as open:
// almost none are protected, and reading each would run into its limits.
func (s *Service) UploadAccess(ctx context.Context, sourceURL string) UploadAccess {
	if !onSoundCloud(sourceURL) {
		return AccessOpen
	}
	ctx, cancel := context.WithTimeout(ctx, uploadReadTimeout)
	defer cancel()
	_, err := s.readTrack(ctx, "soundcloud", sourceURL)
	switch {
	case err == nil:
		return AccessOpen
	case errors.Is(err, download.ErrProtectedSource):
		return AccessProtected
	}
	return AccessUnknown
}

func onSoundCloud(sourceURL string) bool {
	u, err := url.Parse(sourceURL)
	return err == nil && (u.Hostname() == "soundcloud.com" || strings.HasSuffix(u.Hostname(), ".soundcloud.com"))
}

// uploadAccess is what one request has learned so far, by upload address.
type uploadAccess map[string]UploadAccess

func (a uploadAccess) open(key string) bool { return !onSoundCloud(key) || a[key] == AccessOpen }

// uploadAddress is the one public address of a result, or "" if it is not one
// upload.
func uploadAddress(candidate Candidate) string {
	key := preview.SourceKey(candidate.Provider, candidate.SourceURL)
	if canonical, ok := canonicalEvidenceURL(key); ok {
		return canonical
	}
	return key
}

// checkUploads reads, side by side, the SoundCloud uploads that matter and that
// this request has not read yet.
func (s *Service) checkUploads(ctx context.Context, known uploadAccess, candidates []Candidate, matters func(Candidate) bool) {
	var keys []string
	for _, candidate := range candidates {
		key := uploadAddress(candidate)
		if _, read := known[key]; !read && onSoundCloud(key) && matters(candidate) && !slices.Contains(keys, key) {
			keys = append(keys, key)
		}
	}
	answers := make([]UploadAccess, len(keys))
	var wg sync.WaitGroup
	for i, key := range keys {
		wg.Go(func() { answers[i] = s.UploadAccess(ctx, key) })
	}
	wg.Wait()
	for i, key := range keys {
		known[key] = answers[i]
	}
}

// searchUploads asks the providers side by side. SoundCloud is the faster one,
// so its uploads are read while YouTube still searches.
func (s *Service) searchUploads(ctx context.Context, query string, providers []string, limit int, matters func(Candidate) bool) (SourceSearchResponse, uploadAccess) {
	known := make(uploadAccess)
	answers := make([]SourceSearchResponse, len(providers))
	var wg sync.WaitGroup
	for i, provider := range providers {
		wg.Go(func() {
			answers[i] = s.SearchSources(ctx, query, []string{provider}, limit)
			if provider == "soundcloud" {
				s.checkUploads(ctx, known, answers[i].Results, matters)
			}
		})
	}
	wg.Wait()
	found := SourceSearchResponse{Query: query}
	for _, answer := range answers {
		found.Results = append(found.Results, answer.Results...)
		found.Providers = append(found.Providers, answer.Providers...)
		found.partial = found.partial || answer.partial
	}
	return found, known
}

// trackReader is a provider that can describe one upload by its address.
type trackReader interface {
	readTrack(ctx context.Context, sourceURL string) (Candidate, error)
}

func trackReaderOf(provider Provider) trackReader {
	switch p := provider.(type) {
	case *combinedProvider:
		for _, surface := range p.providers {
			if reader := trackReaderOf(surface); reader != nil {
				return reader
			}
		}
	case *romajiProvider:
		return trackReaderOf(p.Provider)
	case trackReader:
		return p
	}
	return nil
}

func (s *Service) readTrack(ctx context.Context, provider, sourceURL string) (Candidate, error) {
	reader := trackReaderOf(s.providers[provider])
	if reader == nil {
		return Candidate{}, errors.New("the provider cannot read one upload")
	}
	return reader.readTrack(ctx, sourceURL)
}

func (p *YTDLPProvider) readTrack(ctx context.Context, sourceURL string) (Candidate, error) {
	// The provider is shared, so its slots bound the reads of all requests.
	if p.metadataEnrichmentSlots != nil {
		select {
		case p.metadataEnrichmentSlots <- struct{}{}:
			defer func() { <-p.metadataEnrichmentSlots }()
		case <-ctx.Done():
			return Candidate{}, ctx.Err()
		}
	}
	out, err := p.runCommand(ctx, p.metadataCommandArgs(sourceURL))
	if err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) && download.SaysProtected(string(exit.Stderr)) {
			return Candidate{}, download.ErrProtectedSource
		}
		return Candidate{}, err
	}
	found := p.candidatesFromOutput(string(out), 1)
	if len(found) == 0 {
		return Candidate{}, errors.New("yt-dlp returned no upload")
	}
	return found[0], nil
}
