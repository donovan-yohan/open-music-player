# Radio and playlist recommendations

`POST /api/v1/radio/recommendations` returns one ordered page for the authenticated listener. Use it for playlist suggestions, personal shuffle, song radio and automatic continuation. Reading a page does not edit a queue or playlist, save a song, record a play or issue media URLs. If the operator connected [household sources](../../docs/catalog.md#household-radio), returning a page can also schedule temporary preparation for this listener’s recommendations.

## Context requests

```json
{"context":"playlist","playlistId":27,"mode":"playlist","sources":"all","limit":5}
```

`context` describes what the listener chose. It is independent of `mode` and `sources`.

| Context | Input | Ranking |
| --- | --- | --- |
| `playlist` | A positive `playlistId` for the caller’s private playlist. No seeds. | Aggregate the list’s artist and genre evidence and compare up to eight evenly spaced tracks, including both ends. Prefer matches to the list over personal fallback. Exclude the entire membership. An empty list can use the profile alone. |
| `song` | One to eight `seedTrackIds` in most-recent-first order or one `seedMbid`, never both. | Give the first song the most weight, including its catalog relationships. Fill gaps from the profile. |
| `library` | Optional `seedTrackIds`, up to eight, most recent first. | With seeds, prefer context matches and give the first seed the most weight. Without seeds, start with personal shuffle. Saved tracks can fill a cold start. |

A missing or inaccessible explicit seed or playlist yields an empty page. For a private playlist, only tracks still accessible in the listener’s Library contribute to sampling and artist or genre evidence. Removed songs do not invalidate the rest of the playlist. The server compares up to 256 of the most frequent artist/genre groups across the private playlist. A manually queued song is not a playlist edit.

- `mode` is required. `playlist` means **Song similarity** in any context. `mix` means **Mix compatibility**. Both use the same personal and musical evidence. Mix also requires a candidate within 5% of the first seed’s tempo (the final saved song for a playlist). It considers tempo, energy and key. With no usable anchor or no compatible song, Mix returns no matches. A live deck may supply `mixBpm` (30–300) for that request only.
- `sources` is required. `all` combines playable Library tracks and offers for unsaved full recordings. `library` restricts playback to owned tracks. `catalog` is for unsaved recordings only. A missing publication, missing grant or rejected copy does not disable the Library. A metadata index, an imported history or a provider link never authorizes audio.
- `excludeTrackIds` (up to 128) and `excludeMbids` (up to 32) exclude queued, dismissed or recently used choices. Excluding a verified Library track also excludes other copies of its recording. Track and playlist IDs are positive signed 64-bit integers. Recording identifiers are canonical lowercase UUIDs. Duplicates count toward input limits.
- `offset` (0–512, default 0) skips ranked candidates after exclusions and before availability checks. Use it when a long queue or station outgrows the exclusion lists. Keep the wire exclusions and variation stable while advancing, count returned rows before local filtering, and still reject repeats locally. An unavailable copy or a change in evidence can shift ranks. The offset never increases the storage probe budget. Restart the window after a context, mode or source change.
- `limit` is 1–10, default 5. `variation` is an optional integer from 0 to 2147483647, default 0. Use a new value for a fresh personal shuffle or refresh, not for each render. The result may change with membership, taste or availability.

```json
{
  "algorithmVersion":"context-radio-v3",
  "recommendations":[
    {"track":{"id":103,"title":"Night Crossing","artist":"Glass Piers","durationMs":180000},"reason":"same_artist"},
    {"recording":{"kind":"song","mbid":"4d514c3e-f514-4e06-855c-4bfef1fc989b","title":"Last Ferry","artist":"Low Tide","durationMs":210000,"sourceId":"043bc197-b36f-4094-ad81-52472390392b","canSave":false},"reason":"related_song"}
  ]
}
```

Each choice contains exactly one `track` or `recording`, a `reason` (`same_artist`, `related_song`, `similar_vibe`, `harmonic_tempo`, `close_tempo`, `new_release` or `your_taste`) and, for Mix only, `bpm` in 30–300. A recording appears at most once. A household offer can still be preparing. It varies artists and albums within a relevance tier. A weaker tier cannot displace a playlist match just to increase variety. It uses [listening preferences](taste-api.md), not a separate DJ profile. No raw history, scores or media credentials appear in the response.

Personal ranking starts from the listener’s current Library, even before a play or import. The server considers the latest 512 saves, 512 play events and 256 favorites in separate windows. A save counts less than a play. A skipped-only track in the event window does not seed taste. A single save can suggest other recordings, but needs another distinct title by that artist, a play, a favorite or a reviewed preference to promote itself above unrelated Library tracks. Bounded artist lookups start with Library artists and alternate with artists found only in reviewed YouTube or Spotify imports. Neither saves nor listening signals change import revisions or go to the optional artist matcher.

Playlist, song and seeded Library requests rank context matches first. Personal fallback prefers Library-backed matches to import-only matches, even for unsaved recordings. A stronger imported title cannot replace a shared artist’s Library lookup sample. Tempo alone comes after personal matches. Mix requires a compatible transition in every group. The same `variation` keeps the order stable for unchanged inputs; change it on refresh to explore alternatives within a group.

Keep the accepted order for the current account, context, membership and mode. Show that page after saved playlist rows. With continuation enabled, play manual requests and remaining explicit tracks before consuming the page. Do not rerank on navigation or when a track finishes. Skip unavailable choices, retain the rest and request another page with exclusions on exhaustion. Dismissal and refresh are not negative feedback or edits to the playlist.

Use ordinary signed Library playback for `track`. For `recording`, request `GET /api/v1/catalog/recordings/{mbid}/stream?sourceId={sourceId}`. This prioritizes the exact offer and can wait for preparation. A `404` means this copy is unavailable. Do not replace it by searching the provider on the client. Recheck `/sources` for that same authorized copy before a buffered handoff. Never convert a recording ID into a Library ID.

`canSave` allows the user to try to keep a recording. It does not mean the file is ready or already saved. `POST /api/v1/catalog/recordings/{mbid}/save` accepts `{"sourceId":"…"}` to keep a verified copy. Add `"like":true` to keep and favorite it in the same transaction. This option cannot be combined with `trackId` or `playlistId`. A successful Like returns `liked:true` even when `saved:false` indicates an existing membership. Omitting `like` leaves favorites untouched.

All versions accept one JSON object of at most 4,096 bytes. Unknown, duplicated, case-mismatched and null fields are invalid. Four active request slots cover intake through ranking. The two-second body deadline is separate from the four-second read and storage deadline. The route uses `Cache-Control: private, no-store`. No matches is `200` with `recommendations: []`, not a provider search. Only `sources: "catalog"` returns `404 CATALOG_NOT_PUBLISHED` when neither a publication nor a household origin is available. A published catalog without eligible streams still returns an empty page. Neither case blocks Library matches for `all`. Invalid input returns `400 INVALID_REQUEST`, missing authentication returns `401`, and a producer outage returns `503 RADIO_UNAVAILABLE`.

## Older Library-only clients

Requests without `context` retain their original wire shapes for deployed clients. Like legacy `GET /starters`, explicit-mode v2 uses `ActiveIndex` for taste: reviewed imports, plays and favorites, not passive saves. Do not retry a failed context request as an older version.

### Request

```json
{"seedTrackIds":[42,27],"excludeTrackIds":[7,9],"limit":3}
```

- `mode`: optional, exactly `playlist` or `mix`. Omission keeps the original `owned-radio-v1` queue continuation. An empty string is invalid.
- `seedTrackIds`: required, 1–8 positive signed 64-bit integer Track IDs, newest first. The first is the track to continue from. The rest describe the preceding playlist or listening context. A single track is valid. Duplicate seeds use their first occurrence. Stale, missing or unowned seeds contribute no evidence.
- `excludeTrackIds`: optional, 0–128 positive signed 64-bit integer Track IDs. Send queued IDs and a bounded recent-history window. These and all seed IDs are excluded, including stale seed IDs. Duplicates count toward the request caps before deduplication.
- `limit`: optional, defaults to 5; when present, it must be an integer from 1 to 10.

### Response

```json
{"algorithmVersion":"owned-radio-v1","recommendations":[{"track":{"id":103,"title":"Example","artist":"Example artist","durationMs":180000},"reason":"harmonic_tempo"}]}
```

The `track` projection uses ordinary playlist Track field names: `id`, `title`, `durationMs` and optional `artist`/`album`. The duration is positive. Results are ordered strongest first and return no more than `limit`.

### Explicit mode (v2)

```json
{"mode":"mix","seedTrackIds":[42,27],"excludeTrackIds":[7,9],"limit":3}
```

`playlist` returns `owned-radio-playlist-v2`. It favors tracks that sound like the seed group, even across artists. Personal choices can reorder matches, never qualify one alone. The server uses this account's current favorites (+4), membership in any of its playlists (+2 once), and its latest 512 play events (+1 per listen up to 3; −2 if there are at least two skips and more skips than listens for that song). Removing the last membership removes that boost. The account profile adds up to 3 points for artist and song preference. Both modes read these signals afresh. The original v1 request ignores them. The server stores no radio recommendation history or dismissals.

`mix` returns `owned-radio-mix-v2`. The first seed sets the tempo unless the client sends `mixBpm`, the deck's current tempo (number, 30–300, Mix only). This affects only this request and never edits track analysis. A missing or unowned first seed always yields no results. Earlier seeds can influence the sound but cannot replace the first seed. Candidates must be within 5% of the target tempo; no usable tempo means no results. Each result includes the candidate's `bpm` (30–300) alongside `track` and `reason`. Half- and double-time matches do not qualify.

The transition earns up to 30 points for tempo proximity. For each seed, Mix compares half the profile score with extra emphasis on energy (up to 5 points). When a pair lacks comparable profiles, Mix can instead compare two local analyzer energy values (up to 16 points). It never compares a local energy measurement to a catalog estimate. A matching non-placeholder genre earns 10 points after ignoring case and normalizing whitespace. Matching the first seed's Camelot key adds only 0.25 points, or 0.125 for matching major/minor mode alone. Neither is required. A suggestion does not guarantee beat or phrase alignment.

Both modes compare energy, valence, danceability, acousticness, and instrumentalness when profiles are available. Each step back retains 85% of the previous weight in Playlist and 50% in Mix. `similar_vibe` describes a close profile match. `close_tempo` describes a nearby BPM without promising a key match. Both modes can also return `harmonic_tempo`. Only Playlist can return `same_artist` among the two modes. The response contains no raw profiles or listening history.

## Optional ReccoBeats catalog

[ReccoBeats](https://reccobeats.com/docs/documentation/terms-of-service) derives the audio features and aggregates its base metadata from Spotify. The importer uses that metadata to check recording identity. The titles and artists shown to listeners still come from their Library.

`RADIO_CATALOG_PATH` points to a local snapshot read at server startup. A missing or invalid file leaves local ranking available. Radio requests never call ReccoBeats or MusicBrainz. Only verified, unedited public recordings qualify for catalog data. Matching uses the canonical title, artist, recording ID, and duration, not per-user display edits. A profile can supply missing BPM or major/minor information but never overwrites local analysis or corrections. It does not create a beat grid or write to `track_analysis`.

The `radio-catalog` command takes an approved list of 1–50 public recordings (up to 100 ISRCs), not a user account or playlist. Example `public.json`:

```json
[{"mbid":"007cefd7-58f5-434a-b772-6e8365f37cd7","title":"Something Comforting","artist":"Porter Robinson","durationMs":281933}]
```

From `backend/`, `go run ./cmd/radio-catalog -in public.json -out radio.json` resolves recording IDs through MusicBrainz and looks up the resulting ISRCs on ReccoBeats. The command joins track metadata and features by release ID and ISRC. It keeps matching titles and artists within two seconds of the supplied duration. Conflicting releases and misses are omitted. A successful run replaces the whole snapshot, not just the listed entries. A failed run or zero matches leaves the previous file intact. Set `RADIO_CATALOG_PATH` to the absolute path of `radio.json` and restart the server after each refresh.

[Background enrichment](radio-enrichment.md) is a separate, server-wide opt-in. It can backfill and refresh eligible Library recordings outside the approved list. It is off by default and does not modify the snapshot.

The command creates a private file (mode `0600`). If the server runs as another user, grant that account read access after every refresh, before restarting. For example, assign a dedicated server group and set mode `0640`. The server also needs access to the parent directories.

## Original queue continuation

Requests without `mode` use these reason tokens:

- `harmonic_tempo`: the effective analyzed Camelot keys match and the candidate tempo is within 5% of an owned seed; both tempos must be in 30–300 BPM.
- `same_artist`: there is shared canonical artist evidence even without analysis. If both tracks have verified MusicBrainz artist IDs, those must match; otherwise a non-placeholder canonical name can match case-insensitively with surrounding whitespace ignored. Per-user display corrections are returned but do not supply ranking evidence.

A candidate's strongest single seed match determines its order: both signals, harmonic only, then artist only. Within that order, prefer the earlier request position, then smaller absolute BPM difference for harmonic matches, then smaller Track ID. An unavailable candidate does not compete for final rank or quota.

## Search and playback limits

Each read considers at most 1,024 unexcluded Library memberships in a single account snapshot. Variation zero starts at the highest track ID. On refresh, context requests can start farther back and wrap to the newest songs so a large collection isn't stuck on one slice. Before scoring, the server gives priority to playlist and seed artists, genres and profile credits. Placeholder labels do not count as matches. At most 256 eligible Library songs and, when requested, 256 granted recordings reach the scorer. Other users' private tracks, missing storage descriptors and unknown durations are excluded.

The server checks stored audio for up to 32 matches. Version 1 checks in exploration order. Version 2 scores the candidate window first and checks the strongest matches. Version 3 keeps room for up to one result page from each source in that budget, then ranks the choices together. For existing Library and published catalog results the server drops missing or empty objects and rechecks ownership and source before applying the result limit. Household proposals reserve work only after ranking. They do not need a stored object until playback or save. The route does not decode audio or guarantee later availability. Library playback still requires `POST /api/v1/playback/urls` and normal preparation. Catalog playback uses its own authorized stream route.
