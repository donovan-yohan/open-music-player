# Recording sources

One MusicBrainz recording can have several copies. Open **Sources** for the recording to compare them. Choose a Library copy to play that specific file. A different take with the same title stays a different recording. A link opens the provider; it is not streaming permission. An album listing says nothing about which version of a song is inside.

| Item | Identity and lifetime | Available actions |
| --- | --- | --- |
| Recording | MusicBrainz recording ID | Inspect sources |
| Library copy | Account membership and track ID | Play that copy |
| Authorized catalog copy | Active grant and source ID | Play, save if permitted |
| YouTube or SoundCloud result | Validated link for this recording | Open original |
| Soulseek listing | Peer-reported audio details for this search | Compare only |
| Prowlarr release | Indexer result for a release group | Compare only |

Recordings and release groups come from public metadata. Stored audio details come from the individual copy, not the recording's duration or a peer's claims. Nothing here merges tracks, changes a playlist, picks another file for a queued occurrence, or carries audio analysis from one copy to another. Takeout imports and recommendations do not run provider searches.

## Discover and Sources

Use the existing authenticated API under `/api/v1`. Keep normal Discover, uploads, podcasts and the published catalog intact. Never treat an error or a missing publication as permission to send text to a peer network.

* When a sealed metadata index is mounted but no catalog is published, the existing `CATALOG_NOT_PUBLISHED` response to catalog search or releases advertises `recordings` in `X-SoundQ-Sources` (comma-separated, independent of `rss`). For a nonempty query, **Find recordings** opens `GET /catalog/source-search?kind=song&q=…&limit=20&offset=0`. The response has the usual catalog page shape. When `offersEnabled` is true, **Albums** uses the same endpoint with `kind=album`. This search stays local. Do not infer availability by probing a server without the capability.
* Each snapshot entry includes `indexRef`, an opaque string matching `^[0-9a-f]{64}\.[0-9a-f]{16}$`. Carry it with the selected kind and `mbid`, never as a numeric ID. `GET /catalog/recordings/{mbid}/sources?indexRef=…` returns a Sources response with the same `recording.indexRef`. **Find more** adds `lookup=providers` only on request. Snapshot rows have no radio, save, reject, or add-to-playlist controls. Exact Library copies can still play. Open an album's existing release listings only on demand with `GET /catalog/release-groups/{mbid}/offers?indexRef=…`. These are release groups, not individual song files. Published catalog requests omit `indexRef` and retain their existing behavior.
* A playable source may contain `audio` with optional `format` (`mp3`, `flac`, `opus`, `vorbis`, `aac`, `alac`, `wav`, `aiff`), `origin` (`youtube`, `soundcloud`, `catalog`), `sizeBytes`, `durationMs`, `bitrateKbps`, `sampleRateHz`. Unknown facts are omitted. Keep the source playable when optional details are absent. A link cannot acquire playback or save rights through this field.
* Only eligible Sources responses include a top-level `soulseekSearchId` (canonical UUID). Before **Search Soulseek**, explain that the artist and title go to peers. No peer request on typing, opening, restoring or retrying other providers. On this action only, `POST /catalog/recordings/{mbid}/soulseek` with JSON `{"searchId":"…"}` plus `indexRef` for a snapshot recording. No query parameters, private library labels, usernames, URLs or free text. Do not replay the POST automatically.
* The response is `{"recordingMbid":"…","searchId":"…","partial":false,"listings":[{"format":"flac","sizeBytes":23177123,"durationMs":183000,"sampleRateHz":44100,"bitDepth":16}]}`. Require both echoed IDs to match the request. At most 24 distinct listings. Formats: `flac`, `mp3`, `opus`, `ogg`, `wav`, `m4a`, `aac`, `alac`, `aiff`. Size is required (1–1099511627776 bytes). Optional positive integers: duration in ms up to 86400000, bitrate in kbps up to 20000, sample rate in Hz up to 768000, bit depth up to 64. These details are **reported by peers**, not verified. Listings have no play, save, open, download, reject or import action. They are never a `Source`.
* A completed empty result is different from a partial response or a provider outage. Keep other sources usable while the peer search runs or fails. Drop results on a different account, selection, visit or closed sheet. A stale selection (`409`) needs a fresh local read, not another automatic outbound search. An unavailable provider (`503`) does not mean no matches.
