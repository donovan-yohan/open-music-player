package podcast

import (
	"bytes"
	"cmp"
	"crypto/sha256"
	"encoding/hex"
	"encoding/xml"
	"errors"
	"io"
	"mime"
	"net/mail"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"golang.org/x/net/html"
)

const (
	rssByteLimit  = 12 << 20
	rssItemLimit  = 4096
	rssFieldLimit = 256 << 10
	rssIndexLimit = 8 << 20
)

// A record is the channel or the one item currently being decoded.
type rssRecord struct {
	fields  map[string]string
	image   string
	episode Episode
}

// ParseFeed returns a complete snapshot or an error, never a partially parsed archive.
func ParseFeed(src Source, raw []byte, location *time.Location) (*Show, error) {
	if len(raw) > rssByteLimit {
		return nil, errors.New("podcast RSS too large")
	}
	if location == nil {
		location = time.UTC
	}
	show := &Show{ID: src.ID, Aliases: slices.Clone(src.Aliases)}
	d := xml.NewDecoder(bytes.NewReader(bytes.TrimPrefix(raw, []byte("\uFEFF"))))
	var rootSeen bool
	var path []string
	var field strings.Builder
	var channel, item rssRecord
	var channelImage string
	seen := make(map[string]bool)
	items, indexBytes := 0, 0
	for tokens := 0; ; tokens++ {
		tok, err := d.Token()
		if err == io.EOF {
			break
		}
		if err != nil || tokens >= 300000 {
			return nil, errors.New("invalid or oversized podcast XML")
		}
		switch v := tok.(type) {
		case xml.Directive:
			return nil, errors.New("podcast XML directives not supported")
		case xml.StartElement:
			name := rssName(v.Name)
			path = append(path, name)
			if len(path) > 32 || len(v.Attr) > 128 {
				return nil, errors.New("podcast XML structure too large")
			}
			switch len(path) {
			case 1:
				version := rssAttr(v, "version")
				if name != "rss" || rootSeen || (version != "" && version != "2.0") {
					return nil, errors.New("expected one RSS 2.0 document")
				}
				rootSeen = true
			case 2:
				if name != "channel" || channel.fields != nil {
					return nil, errors.New("expected one RSS channel")
				}
				channel.fields = make(map[string]string)
			case 3:
				field.Reset()
				if name == "item" {
					items++
					if items > rssItemLimit {
						return nil, errors.New("too many podcast items")
					}
					item = rssRecord{fields: make(map[string]string)}
				} else if name == "itunes:image" {
					channel.image = rssURL(rssAttr(v, "href"))
				}
			case 4:
				field.Reset()
				if path[2] == "item" {
					switch name {
					case "itunes:image":
						item.image = rssURL(rssAttr(v, "href"))
					case "enclosure":
						item.enclosure(v)
					}
				}
			}
		case xml.CharData:
			if len(v) > rssFieldLimit || (len(path) < 3 && len(bytes.TrimSpace(v)) != 0) {
				return nil, errors.New("invalid podcast XML text")
			}
			if len(path) == 3 && path[2] != "item" || len(path) == 4 {
				if field.Len()+len(v) > rssFieldLimit {
					return nil, errors.New("podcast field too large")
				}
				field.Write(v)
			}
		case xml.EndElement:
			switch len(path) {
			case 4:
				if path[2] == "item" {
					switch path[3] {
					case "title", "itunes:title", "guid", "link", "pubDate", "itunes:duration", "itunes:episode",
						"description", "content:encoded", "itunes:summary", "itunes:subtitle":
						item.fields[path[3]] = field.String()
					}
				} else if path[2] == "image" && path[3] == "url" {
					channelImage = rssURL(field.String())
				}
				field.Reset()
			case 3:
				if path[2] != "item" {
					if path[2] == "title" || path[2] == "itunes:title" {
						channel.fields[path[2]] = field.String()
					}
					break
				}
				e := item.finish(src, location)
				if e.ID != "" && !seen[e.ID] {
					indexBytes += len(e.titleWords) + len(e.noteWords)
					if indexBytes > rssIndexLimit {
						return nil, errors.New("podcast search index too large")
					}
					show.Episodes = append(show.Episodes, e)
					seen[e.ID] = true
				}
			}
			path = path[:len(path)-1]
		}
	}
	show.Title = channel.title()
	if show.Title == "" || len(show.Episodes) == 0 {
		return nil, errors.New("missing podcast title or playable items")
	}
	for i := range show.Episodes {
		e := &show.Episodes[i]
		e.Show = show.Title
		e.ArtworkURL = cmp.Or(e.ArtworkURL, channel.image, channelImage)
		e.HasArtwork = e.ArtworkURL != ""
		if e.PageURL == rssPath(e.AudioURL) || e.PageURL == rssPath(e.ArtworkURL) {
			e.PageURL = ""
		}
	}
	return show, nil
}

func rssName(n xml.Name) string {
	switch n.Space {
	case "":
		return n.Local
	case "http://www.itunes.com/dtds/podcast-1.0.dtd", "https://www.itunes.com/dtds/podcast-1.0.dtd":
		return "itunes:" + n.Local
	case "http://purl.org/rss/1.0/modules/content/":
		return "content:" + n.Local
	}
	return ""
}

func rssAttr(v xml.StartElement, key string) string {
	for _, a := range v.Attr {
		if a.Name.Space == "" && a.Name.Local == key {
			return a.Value
		}
	}
	return ""
}

func (r *rssRecord) enclosure(v xml.StartElement) {
	if r.episode.AudioURL != "" {
		return
	}
	media, _, err := mime.ParseMediaType(rssAttr(v, "type"))
	if err != nil {
		return
	}
	switch media {
	case "audio/mpeg", "audio/mp3":
		media = "audio/mpeg"
	case "audio/mp4", "audio/m4a", "audio/x-m4a":
		media = "audio/mp4"
	case "audio/ogg":
	default:
		return
	}
	size, err := strconv.ParseUint(rssAttr(v, "length"), 10, 63)
	if err != nil {
		size = 0
	}
	r.episode = Episode{AudioURL: rssURL(rssAttr(v, "url")), MediaType: media, SizeBytes: int64(size)}
}

func (r rssRecord) title() string {
	return rssClip(rssText(cmp.Or(strings.TrimSpace(r.fields["title"]), r.fields["itunes:title"])), 1024)
}

func (r rssRecord) finish(src Source, loc *time.Location) Episode {
	e := r.episode
	e.Title = r.title()
	if e.Title == "" || e.AudioURL == "" {
		return Episode{}
	}
	f := r.fields
	key := "guid:" + strings.TrimSpace(f["guid"])
	if key == "guid:" {
		key = "audio:" + enclosureIdentity(e.AudioURL)
	}
	// NUL is not a valid XML character or part of a configured ID or URL.
	sum := sha256.Sum256([]byte(src.ID + "\x00" + src.URL + "\x00" + key))
	e.ID = hex.EncodeToString(sum[:])
	e.ShowID = src.ID
	e.ArtworkURL = r.image
	if !strings.Contains(f["link"], "?") {
		e.PageURL = rssURL(f["link"])
	}
	e.PublishedAt = rssDate(strings.TrimSpace(f["pubDate"]), loc)
	if !e.PublishedAt.IsZero() {
		e.Date = e.PublishedAt.In(loc).Format(time.DateOnly)
	}
	e.DurationMS = rssDuration(strings.TrimSpace(f["itunes:duration"]))
	e.titleWords = rssClip(episodeWords(e.Title+" "+rssClip(f["itunes:episode"], 32)), 4096)
	var notes []string
	for _, k := range []string{"description", "content:encoded", "itunes:summary", "itunes:subtitle"} {
		text := rssText(f[k])
		if text != "" && !slices.Contains(notes, text) {
			notes = append(notes, text)
		}
	}
	if len(notes) > 0 {
		e.Summary = notes[0]
		if len(e.Summary) > 512 {
			prefix := rssClip(e.Summary, 512-len("…"))
			if end := strings.LastIndexByte(prefix, ' '); end > 0 {
				prefix = prefix[:end]
			}
			e.Summary = strings.TrimRight(prefix, " ·") + "…"
		}
	}
	e.noteWords = rssClip(episodeWords(strings.Join(notes, " ")), 16<<10)
	return e
}

func rssDate(value string, loc *time.Location) time.Time {
	t, err := mail.ParseDate(value)
	if err != nil {
		t, err = time.Parse(time.RFC3339, value)
	}
	if err != nil {
		t, err = time.ParseInLocation(time.DateOnly, value, loc)
	}
	if err != nil || t.UTC().Year() < 1 || t.UTC().Year() > 9999 {
		return time.Time{}
	}
	return t.UTC()
}

func rssDuration(value string) int64 {
	parts := strings.SplitN(value, ":", 4)
	if len(parts) > 3 {
		return 0
	}
	var seconds int64
	for i, p := range parts {
		n, err := strconv.ParseUint(p, 10, 31)
		if err != nil || (i > 0 && n >= 60) {
			return 0
		}
		seconds = seconds*60 + int64(n)
	}
	// Treat out-of-range publisher hints as unknown. They must not invalidate
	// the entire page in a client that converts this hint into a duration.
	if seconds > 24*60*60 {
		return 0
	}
	return seconds * 1000
}

func rssURL(value string) string {
	if u := parsePublicURL(value, true); u != nil {
		return u.String()
	}
	return ""
}

// Some archives use a single download endpoint and identify the episode only
// by query string. Keep those keys in the hash, not transient CDN signatures.
func enclosureIdentity(raw string) string {
	base, query, _ := strings.Cut(raw, "?")
	values, err := url.ParseQuery(query)
	if err != nil {
		return raw
	}
	for key := range values {
		name := strings.ToLower(key)
		switch name {
		case "sig", "signature", "expires", "token", "policy", "key-pair-id":
			values.Del(key)
		default:
			if strings.HasPrefix(name, "x-amz-") || strings.HasPrefix(name, "x-goog-") {
				values.Del(key)
			}
		}
	}
	if len(values) == 0 {
		return base
	}
	return base + "?" + values.Encode()
}

func rssPath(raw string) string {
	path, _, _ := strings.Cut(raw, "?")
	return path
}

func rssClip(s string, n int) string {
	if len(s) <= n {
		return s
	}
	for !utf8.RuneStart(s[n]) {
		n--
	}
	return strings.Clone(s[:n])
}

var rssTextURL = regexp.MustCompile(`(?i)https?://[^\s]+`)

// Flatten publisher markup to plain, readable paragraphs. Drop link menus and
// labels left dangling after URL removal, but keep linked topic titles.
func rssText(value string) string {
	if value == "" {
		return ""
	}
	z := html.NewTokenizer(strings.NewReader(value))
	var text, result strings.Builder
	var hidden, linked, prose bool
	links := 0
	flush := func() {
		raw := text.String()
		plain := rssTextURL.ReplaceAllString(raw, " ")
		line := strings.Join(strings.FieldsFunc(plain, func(r rune) bool { return unicode.IsSpace(r) || unicode.IsControl(r) }), " ")
		if line != "" && !(links > 1 && !prose) && !(raw != plain && strings.HasSuffix(line, ":")) {
			if result.Len() > 0 {
				result.WriteString(" · ")
			}
			result.WriteString(line)
		}
		text.Reset()
		links, prose = 0, false
	}
	for {
		switch token := z.Next(); token {
		case html.ErrorToken:
			flush()
			return result.String()
		case html.StartTagToken, html.EndTagToken:
			name, _ := z.TagName()
			switch string(name) {
			case "script", "style":
				hidden = token == html.StartTagToken
			case "a":
				linked = token == html.StartTagToken
				if linked {
					links++
				}
			case "p", "div", "li", "h1", "h2", "h3", "h4", "h5", "h6":
				flush()
			}
		case html.TextToken:
			if !hidden {
				b := z.Text()
				if !linked && !prose {
					prose = bytes.IndexFunc(b, func(r rune) bool { return unicode.IsLetter(r) || unicode.IsNumber(r) }) >= 0
				}
				text.Write(b)
				text.WriteByte(' ')
			}
		}
	}
}
