# Signed audio URL API

The signed audio URL endpoint is the backend control-plane path for direct object storage/CDN playback and downloads: authenticate, authorize library ownership, stat the object, and issue short-lived bearer URLs. Normal playback/download clients should use these descriptors and fetch audio bytes directly from object storage/CDN. The backend no longer registers `/api/v1/stream/{track_id}` in the normal route table.

## Endpoint

`POST /api/v1/playback/urls`

Authentication: required bearer access token.

Request:

```json
{
  "trackIds": [42],
  "ttlSeconds": 600
}
```

- `trackIds`: required, 1-50 positive track IDs. Non-positive IDs are rejected with `400 INVALID_REQUEST`.
- `ttlSeconds`: optional. Server clamps to 1-30 minutes and defaults to 10 minutes.

Response:

```json
{
  "urls": [
    {
      "trackId": 42,
      "url": "https://object-storage/...signed...",
      "expiresAt": "2026-06-03T12:00:00Z",
      "contentType": "audio/mpeg",
      "sizeBytes": 1234567,
      "etag": "abc123",
      "storageKeyVersion": "v7"
    }
  ],
  "unavailable": [
    {
      "trackId": 43,
      "code": "audio_unavailable",
      "message": "track has no stored audio object"
    }
  ]
}
```

Signed URLs are bearer credentials. Do not log them, store them long term, or send them to analytics.

### Exact Library selection

For one track, pass the selected Library row's `source_revision` (requested in the Library `fields` list) as `librarySourceRevision`. The request must supply exactly one ID and a 64-character lowercase hexadecimal revision. Only omission selects ordinary playback; an empty, null, wrongly typed, or malformed revision returns `400 INVALID_REQUEST` without falling back.

A successful exact descriptor echoes `librarySourceRevision` and includes `sourceSha256` for the selected rendition. The revision binds the account, membership and rendition incarnations, and the Library catalog duration; that duration is not a verified source extent. A removed membership returns `404 TRACK_NOT_FOUND`; a stale revision returns `409 LIBRARY_SOURCE_CHANGED`. The server checks the same revision in a fresh database snapshot after object stat and again after signing and any optional duration proof. The final snapshot is the issuance decision: no URL is returned if that check fails, and later changes do not revoke a previously issued URL.

### Optional exact source duration

Use `POST /api/v1/playback/urls?includeSourceDuration=1` with either request form to request a duration proof for one distinct track ID. The query option must appear once with value `1`; requests without the opt-in and requests with multiple distinct IDs do not open object bodies on the backend.

An eligible immutable download WAV can return `sourceDurationMs` alongside `sourceRevision`. It is a positive integer, `floor(source frames * 1000 / source sample rate)`, from whole PCM16 mono/stereo frames. The backend checks the full internal storage GET against the recorded size and SHA-256. If eligibility, byte verification, or bounded read completion fails, `sourceDurationMs` is omitted and the ordinary signed URL remains usable. Clients must handle omission; catalog duration is not this proof.

## Error behavior

- Missing/invalid auth: `401` from auth middleware.
- Missing track, nonexistent track, or track not in the authenticated user's library: `404 TRACK_NOT_FOUND`. The endpoint intentionally uses one response so callers cannot distinguish global track existence from library membership.
- Track has no storage key: returned in `unavailable` with `audio_unavailable`.
- Storage object stat fails/missing object: returned in `unavailable` with `artifact_missing`.
- Presign failure after authorization/object stat: `500 INTERNAL_ERROR` with no signed URL in the response.
- The handler does not inline a `/stream` URL or automatically proxy on unavailable items. `/api/v1/stream/{track_id}` is not registered in the normal backend route table; legacy clients must migrate to signed URL descriptors instead of relying on Go byte proxying.

## Storage / CORS / Range notes

The backend uses the same `storage.Client` object path as uploads for `StatObject` and MinIO presigned GET issuance. Object storage or CDN configuration must allow the client origin to issue `GET`/`HEAD` with `Range` headers and expose at least `Accept-Ranges`, `Content-Length`, `Content-Range`, `Content-Type`, and `ETag` for browser playback and download validation.
