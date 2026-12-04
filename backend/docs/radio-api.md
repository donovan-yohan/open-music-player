# Similar-track radio API

`POST /api/v1/radio/recommendations` is an authenticated, read-only way to look for a continuation in the caller's existing Library. It does not update a queue/playlist/history, acquire tracks, emit listening events, or issue media URLs.

## Request

```json
{"seedTrackIds":[42,27],"excludeTrackIds":[7,9],"limit":3}
```

- `seedTrackIds`: required, 1–8 positive signed 64-bit integer Track IDs, newest first. The first is the queue's final track; remaining IDs are earlier tracks heard in that queue. The final track alone is valid. Duplicate seeds use their first occurrence; stale, missing or unowned seeds contribute no evidence.
- `excludeTrackIds`: optional, 0–128 positive signed 64-bit integer Track IDs. Send queued IDs and a bounded recent-history window. These and all seed IDs are excluded, including stale seed IDs. Duplicates count toward the request caps before deduplication.
- `limit`: optional, defaults to 5; when present, it must be an integer from 1 to 10.
- The body must be a single JSON object of at most 4,096 bytes. Unknown, duplicate or case-mismatched keys and explicit `null` are invalid. The route gives the body two seconds from entry to complete. The four active request slots cover body intake through recommendation work; the separate four-second repository/storage budget starts only after body intake succeeds.

## Response

```json
{"algorithmVersion":"owned-radio-v1","recommendations":[{"track":{"id":103,"title":"Example","artist":"Example artist","durationMs":180000},"reason":"harmonic_tempo"}]}
```

The `track` projection uses ordinary playlist Track field names: `id`, `title`, `durationMs` and optional `artist`/`album`. The duration is positive. Results are ordered strongest first and return no more than `limit`. A valid request with no defensible match returns `200` and `recommendations: []`; there is no random or popularity fallback. Invalid requests return `400 INVALID_REQUEST`, missing/invalid authentication returns `401`, and an unavailable producer returns `503 RADIO_UNAVAILABLE` instead of disguising an operational failure as an empty result. Responses to the registered route use `Cache-Control: private, no-store`.

Reasons are versioned machine tokens, not presentation strings:

- `harmonic_tempo`: the effective analyzed Camelot keys match and the candidate tempo is within 5% of an owned seed; both tempos must be in 30–300 BPM.
- `same_artist`: there is shared canonical artist evidence even without analysis. If both tracks have verified MusicBrainz artist IDs, those must match; otherwise a non-placeholder canonical name can match case-insensitively with surrounding whitespace ignored. Per-user display corrections are returned but do not supply ranking evidence.

A candidate's strongest single seed match determines its order: both signals, harmonic only, then artist only. Within that order, prefer the earlier request position, then smaller absolute BPM difference for harmonic matches, then smaller Track ID. An unavailable candidate does not compete for final rank or quota.

This is a bounded search, not a Library-wide nearest-neighbor guarantee. On a single account-scoped snapshot the producer examines up to 1,024 unexcluded membership IDs (highest Track IDs first) and projects features for at most 256 DB-eligible candidates, excluding foreign/private rows, missing storage descriptors and unknown durations. Up to 32 positive matches in exploration order get a stored-object check; missing or zero-byte objects are dropped and surviving ownership/source rows are freshly checked before ranking. The route does not decode media and cannot guarantee later availability. Use the returned numeric ID through ordinary `POST /api/v1/playback/urls` and the normal playback preparation flow, which can still decline.
