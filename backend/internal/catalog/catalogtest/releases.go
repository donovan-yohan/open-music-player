package catalogtest

import (
	"encoding/json"
	"fmt"
	"reflect"
)

// Object is a MusicBrainz reply, or a part of one.
type Object = map[string]any

func id(kind, n int) string { return fmt.Sprintf("%08x-0000-4000-8000-%012d", kind<<24|n, n) }

func GroupID(n int) string     { return id(0x10, n) }
func EditionID(n int) string   { return id(0x20, n) }
func RecordingID(n int) string { return id(0x50, n) }

// Credited is an artist credit of several names.
func Credited(names ...string) []any {
	var out []any
	for i, name := range names {
		credit := Object{"name": name, "artist": Object{"id": id(0x30, len(name)), "name": name}}
		if i+1 < len(names) {
			credit["joinphrase"] = " & "
		}
		out = append(out, credit)
	}
	return out
}

// Track is a row of a disc. A nil in more removes a field.
func Track(position, recording int, more Object) Object {
	t := Object{"id": id(0x40, recording*1000+position), "position": position, "number": fmt.Sprint(position), "title": fmt.Sprintf("Song %d", recording),
		"length": 1000 * recording, "artist-credit": Credited("Act"), "recording": Object{"id": RecordingID(recording)}}
	for k, v := range more {
		if t[k] = v; v == nil {
			delete(t, k)
		}
	}
	return t
}

func Disc(position int, format string, tracks ...any) Object {
	d := Object{"position": position, "track-count": len(tracks), "track-offset": 0}
	if format != "" {
		d["format"] = format
	}
	if len(tracks) > 0 {
		d["tracks"] = tracks
	}
	return d
}

func Edition(n int, date, country string, media ...any) Object {
	return Object{"id": EditionID(n), "title": "Lantern", "artist-credit": Credited("Act"), "date": date, "country": country, "status": "Official",
		"disambiguation": "", "media": append([]any{}, media...)}
}

// ReleaseGroup has its editions beside it, which MusicBrainz sends the other way around.
func ReleaseGroup(n int, kind string, editions ...Object) Object {
	return Object{"id": GroupID(n), "title": "Lantern", "primary-type": kind, "first-release-date": "2025-12-01", "artist-credit": Credited("Act"), "releases": append([]Object{}, editions...)}
}

// Exported turns a group into the rows catalog-export writes for it. An artist
// credit equal to the one above it is left out.
func Exported(group Object) (rows []string) {
	encode := func(v any, start string) string {
		b, err := json.Marshal(v)
		if err != nil {
			panic(err)
		}
		// Rows start with their ID.
		var fields map[string]json.RawMessage
		if json.Unmarshal(b, &fields) != nil {
			panic("not an object")
		}
		delete(fields, "id")
		rest, _ := json.Marshal(fields)
		return `{"id":"` + start + `",` + string(rest[1:])
	}
	trim := func(from Object, above any) Object {
		out := Object{}
		for k, v := range from {
			if k != "artist-credit" || !reflect.DeepEqual(v, above) {
				out[k] = v
			}
		}
		return out
	}
	placed := func(track, above any) Object {
		out := trim(track.(Object), above)
		delete(out, "id")
		return out
	}
	var editions []Object
	var tracklists []string
	for _, e := range group["releases"].([]Object) {
		var summary, discs []Object
		for _, m := range e["media"].([]any) {
			about, disc := Object{}, Object{}
			for k, v := range m.(Object) {
				switch k {
				case "tracks", "data-tracks":
					var tracks []Object
					for _, t := range v.([]any) {
						tracks = append(tracks, placed(t, e["artist-credit"]))
					}
					disc[k] = tracks
				case "pregap":
					disc[k] = placed(v, e["artist-credit"])
				case "track-offset":
				default:
					about[k] = v
				}
			}
			summary, discs = append(summary, about), append(discs, disc)
		}
		short := trim(e, group["artist-credit"])
		short["media"] = append([]Object{}, summary...)
		editions = append(editions, short)
		release := e["id"].(string)
		tracklists = append(tracklists, `{"release":`+encode(Object{"release-group": group["id"], "media": append([]Object{}, discs...)}, release)+`}`)
	}
	row := trim(group, nil)
	row["releases"] = append([]Object{}, editions...)
	return append([]string{`{"group":` + encode(row, group["id"].(string)) + `}`}, tracklists...)
}
