# Similar-track radio API

`POST /api/v1/radio/recommendations` is an authenticated, read-only way to look for a continuation in the caller's existing Library. It does not update a queue/playlist/history, acquire tracks, emit listening events, or issue media URLs.

For songs **outside** the Library, use the separate [catalog recommendation
and stream endpoints](../../docs/catalog.md#radio-and-playlists). A playlist
suggestion is not a queue entry. Playing a catalog source does not create a
track or authorize retention. The Library endpoint below is unchanged.

## Request

```json
{"seedTrackIds":[42,27],"excludeTrackIds":[7,9],"limit":3}
```

- `mode`: optional, exactly `playlist` or `mix`. Omission keeps the original `owned-radio-v1` queue continuation. An empty string is invalid.
- `seedTrackIds`: required, 1–8 positive signed 64-bit integer Track IDs, newest first. The first is the track to continue from. The rest describe the preceding playlist or listening context. A single track is valid. Duplicate seeds use their first occurrence. Stale, missing or unowned seeds contribute no evidence.
- `excludeTrackIds`: optional, 0–128 positive signed 64-bit integer Track IDs. Send queued IDs and a bounded recent-history window. These and all seed IDs are excluded, including stale seed IDs. Duplicates count toward the request caps before deduplication.
- `limit`: optional, defaults to 5; when present, it must be an integer from 1 to 10.
- The body must be a single JSON object of at most 4,096 bytes. Unknown, duplicate or case-mismatched keys and explicit `null` are invalid. The route gives the body two seconds from entry to complete. The four active request slots cover body intake through recommendation work; the separate four-second repository/storage budget starts only after body intake succeeds.

## Response

```json
{"algorithmVersion":"owned-radio-v1","recommendations":[{"track":{"id":103,"title":"Example","artist":"Example artist","durationMs":180000},"reason":"harmonic_tempo"}]}
```

The `track` projection uses ordinary playlist Track field names: `id`, `title`, `durationMs` and optional `artist`/`album`. The duration is positive. Results are ordered strongest first and return no more than `limit`. A valid request with no defensible match returns `200` and `recommendations: []`; there is no random or popularity fallback. Invalid requests return `400 INVALID_REQUEST`, missing/invalid authentication returns `401`, and an unavailable producer returns `503 RADIO_UNAVAILABLE` instead of disguising an operational failure as an empty result. Responses to the registered route use `Cache-Control: private, no-store`.

## Song radio

```json
{"mode":"mix","seedTrackIds":[42,27],"excludeTrackIds":[7,9],"limit":3}
```

`playlist` returns `owned-radio-playlist-v2`. It favors tracks that sound like the seed group, even across artists. Personal choices can reorder matches, never qualify one alone. The server uses this account's current favorites (+4), membership in any of its playlists (+2 once), and its latest 512 play events (+1 per listen up to 3; −2 if there are at least two skips and more skips than listens for that song). Removing the last membership removes that boost. An optional [imported profile](taste-api.md) adds up to 3 points for artist and song preference. The server reads these signals afresh. It stores no radio recommendation history or dismissals. Mix and legacy radio ignore these signals.

`mix` returns `owned-radio-mix-v2`. The first seed sets the tempo unless the client sends `mixBpm`, the deck's current tempo (number, 30–300, Mix only). This affects only this request and never edits track analysis. A missing or unowned first seed always yields no results. Earlier seeds can influence the sound but cannot replace the first seed. Candidates must be within 5% of the target tempo; no usable tempo means no results. Each result includes the candidate's `bpm` (30–300) alongside `track` and `reason`. Half- and double-time matches do not qualify.

The transition earns up to 30 points for tempo proximity. For each seed, Mix compares half the profile score with extra emphasis on energy (up to 5 points). When a pair lacks comparable profiles, Mix can instead compare two local analyzer energy values (up to 16 points). It never compares a local energy measurement to a catalog estimate. A matching non-placeholder genre earns 10 points after ignoring case and normalizing whitespace. Matching the first seed's Camelot key adds only 0.25 points, or 0.125 for matching major/minor mode alone. Neither is required. A suggestion does not guarantee beat or phrase alignment.

Both modes compare energy, valence, danceability, acousticness, and instrumentalness when profiles are available. Each step back retains 85% of the previous weight in Playlist and 50% in Mix. `similar_vibe` describes a close profile match. `close_tempo` describes a nearby BPM without promising a key match. Both modes can also return `harmonic_tempo`. Only Playlist can return `same_artist` among the two modes. The response contains no raw profiles or listening history.

### Optional ReccoBeats catalog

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

All versions examine up to 1,024 unexcluded Library memberships, highest Track IDs first, in one account-scoped snapshot. At most 256 candidates qualify for scoring. The query excludes another user's private tracks, missing storage descriptors, and unknown durations. It does not search the whole Library.

The server checks stored audio for up to 32 matches. Version 1 checks in exploration order. Version 2 scores the candidate window first and checks the strongest matches. The server drops missing or empty objects and rechecks ownership and source before applying the result limit. The route does not decode audio or guarantee later availability. Playback still requires `POST /api/v1/playback/urls` and normal preparation.
