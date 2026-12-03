package lyrics

import (
	"context"
	"errors"
	"net/http"
	"regexp"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/google/uuid"
	"golang.org/x/text/cases"
	"golang.org/x/text/unicode/norm"
)

const (
	lrSearchURL              = "https://lrclib.net/api/search"
	amllLookupURL            = "https://api.amll.dev/v1/lyrics/get"
	maxISRCs                 = 3
	metadataMax              = 512
	maxKnownReleaseDeltaMS   = 2000
	maxUnknownReleaseDeltaMS = 500
)

var (
	isrcPattern     = regexp.MustCompile(`^[A-Z]{2}[A-Z0-9]{3}[0-9]{7}$`)
	instrumentalTag = regexp.MustCompile(`(?:^|[\s(\[/-])(?:instrumental|karaoke|off[ -]vocal|inst\.?)(?:$|[\s)\]/-])|インスト(?:ゥルメンタル)?|カラオケ`)
)

type Resolver struct {
	lrURL, amllURL     string
	http               *http.Client
	userAgent          string
	isrcs              func(context.Context, string) ([]string, error)
	lrLimit, amllLimit providerBackoff
}

// New returns a resolver with fixed upstream URLs and no lyric storage. The
// optional recording lookup is called only for a verified canonical MBID;
// pass (*musicbrainz.Client).PlayAlongISRCs as a bound method.
func New(appUserAgent string, isrcs func(context.Context, string) ([]string, error)) *Resolver {
	if appUserAgent = strings.TrimSpace(appUserAgent); appUserAgent == "" || !boundedMetadata(appUserAgent) {
		appUserAgent = "OpenMusicPlayer/1.0.0 (https://github.com/openmusicplayer)"
	}
	return &Resolver{lrURL: lrSearchURL, amllURL: amllLookupURL, http: newHTTPClient(), userAgent: appUserAgent, isrcs: isrcs}
}

func (r *Resolver) Resolve(ctx context.Context, req Request) (Track, error) {
	if err := ctx.Err(); err != nil {
		return Track{}, err
	}
	if !boundedMetadata(req.Title) || !boundedMetadata(req.Artist) || !boundedMetadata(req.Album) || !boundedMetadata(req.Version) || req.DurationMS < 1000 || req.DurationMS > maxDurationMS {
		return Track{}, ErrNotFound
	}
	sig := makeSignature(req)
	if sig.title == "" || sig.artist == "" {
		return Track{}, ErrNotFound
	}
	budget, cancel := context.WithTimeout(ctx, 7*time.Second)
	defer cancel()

	var amllErr error
	if r.isrcs != nil && req.Verified && validRecordingID(req.RecordingID) && !sig.instrumental {
		lookup, cancelLookup := context.WithTimeout(budget, 2500*time.Millisecond)
		codes, lookupErr := r.isrcs(lookup, req.RecordingID)
		if lookup.Err() != nil {
			lookupErr = lookup.Err()
		}
		cancelLookup()
		if lookupErr != nil {
			amllErr = ErrUnavailable
		} else if exact := boundedISRCs(codes); len(exact) > 0 {
			phase, cancelPhase := context.WithTimeout(budget, 2300*time.Millisecond)
			track, err := r.resolveAMLL(phase, sig, exact)
			if phase.Err() != nil {
				err = ErrUnavailable
			}
			cancelPhase()
			if err == nil && ctx.Err() == nil {
				return track, nil
			}
			amllErr = err
		}
	}

	if err := ctx.Err(); err != nil {
		return Track{}, err
	}
	if !sig.metadataEligible {
		if errors.Is(amllErr, ErrUnavailable) {
			return Track{}, ErrUnavailable
		}
		return Track{}, ErrNotFound
	}
	track, err := r.resolveLRCLIB(budget, req, sig)
	if ctx.Err() != nil {
		return Track{}, ctx.Err()
	}
	if budget.Err() != nil || errors.Is(err, ErrUnavailable) || (err != nil && errors.Is(amllErr, ErrUnavailable)) {
		return Track{}, ErrUnavailable
	}
	if err != nil {
		return Track{}, ErrNotFound
	}
	return track, nil
}

type signature struct {
	title, artist, album           string
	durationMS                     int
	instrumental, metadataEligible bool
}

func makeSignature(req Request) signature {
	title, artist, album, version := identity(req.Title), identity(req.Artist), identity(req.Album), identity(req.Version)
	switch album {
	case "unknown", "unknown album", "untitled album", "n/a":
		album = ""
	}
	// Never reconstruct or strip a cut from a cleaned title. If a separate
	// version is known, a metadata-only join needs it verbatim in the source
	// title plus a known release; otherwise only the exact-ISRC path is open.
	versionInTitle := version == "" || hasVersion(title, version)
	return signature{
		title: title, artist: artist, album: album, durationMS: req.DurationMS,
		instrumental:     instrumentalTag.MatchString(version) || hasInstrumentalSuffix(title),
		metadataEligible: versionInTitle && (version == "" || album != ""),
	}
}

func hasInstrumentalSuffix(title string) bool {
	// Recognize only delimited version tags. Inspect stacked suffixes without
	// changing the source title used for matching or disclosure.
	for title != "" {
		prefix, tag := splitTitleSuffix(title)
		if prefix == "" {
			return false
		}
		if instrumentalTag.MatchString(tag) {
			return true
		}
		title = prefix
	}
	return false
}

func splitTitleSuffix(title string) (prefix, tag string) {
	last := len(title) - 1
	if title[last] == ')' || title[last] == ']' {
		// Match the whole final group, not just its innermost annotation.
		var closes []byte
		for i := last; i >= 0; i-- {
			switch title[i] {
			case ')', ']':
				closes = append(closes, title[i])
			case '(', '[':
				close := closes[len(closes)-1]
				if (close == ')') != (title[i] == '(') {
					return "", ""
				}
				closes = closes[:len(closes)-1]
				if len(closes) == 0 {
					return strings.TrimSpace(title[:i]), title[i+1 : last]
				}
			}
		}
		return "", ""
	}
	// Whitespace has already been normalized by identity. Treat typographic
	// dashes like ASCII hyphens only when they delimit a separate tag.
	for i, r := range title {
		if unicode.Is(unicode.Dash, r) && i > 0 && title[i-1] == ' ' {
			end := i + utf8.RuneLen(r)
			if end < len(title) && title[end] == ' ' {
				prefix, tag = strings.TrimSpace(title[:i]), title[end+1:]
			}
		}
	}
	return prefix, tag
}

func hasVersion(title, version string) bool {
	return strings.HasSuffix(title, "("+version+")") || strings.HasSuffix(title, "["+version+"]") || strings.HasSuffix(title, " - "+version)
}

func (s signature) durationCompatible(ms int) bool {
	delta := maxKnownReleaseDeltaMS
	if s.album == "" {
		delta = maxUnknownReleaseDeltaMS
	}
	return ms >= 1000 && ms <= maxDurationMS && ms >= s.durationMS-delta && ms <= s.durationMS+delta
}

func (s signature) matches(title, artist, album string) bool {
	return boundedMetadata(title) && boundedMetadata(artist) && boundedMetadata(album) &&
		identity(title) == s.title && identity(artist) == s.artist && (s.album == "" || identity(album) == s.album)
}

func boundedMetadata(text string) bool {
	return len(text) <= metadataMax && utf8.ValidString(text) && strings.IndexFunc(text, unicode.IsControl) < 0
}

// Preserve punctuation, script and version markers. NFKC handles width and
// compatibility glyphs, not translations, punctuation stripping or aliases.
func identity(text string) string {
	return strings.Join(strings.Fields(cases.Fold().String(norm.NFKC.String(text))), " ")
}

func validRecordingID(raw string) bool {
	id, err := uuid.Parse(raw)
	return err == nil && id != uuid.Nil && id.String() == raw
}

func boundedISRCs(codes []string) []string {
	if len(codes) > 32 {
		return nil
	}
	seen := map[string]bool{}
	var out []string
	for _, code := range codes {
		if !isrcPattern.MatchString(code) {
			return nil
		}
		if !seen[code] {
			if len(out) == maxISRCs {
				return nil
			}
			seen[code] = true
			out = append(out, code)
		}
	}
	return out
}
