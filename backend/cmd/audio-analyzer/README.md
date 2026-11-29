# Local timed-chord worker

`POST /chords` is a private audio-analyzer endpoint. It is off by default and
independent of `/analyze` and `/health`. To opt in, an operator must supply:

- `ANALYZER_CHORDINO_BIN`: absolute path to a trusted, standalone Chordino binary
  (the standalone v1.2.0 CLI is qualified with the synthetic smoke below).
- `ANALYZER_CHORDINO_VERSION`: the exact version reported by `chordino --version`,
  e.g. `1.2.0`. Keep the executable immutable while serving; restart on upgrade.
- `ANALYZER_AUTH_TOKEN`: nonempty shared secret; the caller sends a bearer authorization header.
- A trusted standalone FFmpeg binary on the analyzer's `PATH` (already present in the analyzer runtime image).

Install and review the CLI and its license separately. The service neither installs
nor fetches it. Invalid opt-in configuration disables only the chord worker. Run
this endpoint on a trusted internal network. Scripts and wrappers are not supported.
Cancellation terminates the direct tool process. These process and decoder limits
are not a replacement for container/process isolation.

## Contract

`storage_key` and positive `duration_ms` refer to the committed playable object
in the configured store. `source_sha256` (`sha256:` plus 64 lowercase hex digits)
and `source_bytes` can be omitted if unknown; if supplied, they must match the
complete object read. No source URL, track ID, or title/artist metadata is accepted.
The successful JSON fields are `analyzer` (`chordino`), `analyzer_version`,
`duration_ms` (decoded duration), `source_sha256` (computed from original bytes),
and `segments`. Each segment has `start_ms`, `end_ms` (half-open), and a compact
`symbol`. Gaps remain gaps; `N` is explicit no-chord. Symbols and changes are
estimates, not confidence scores. Publish only against the still-current committed
source and compare the returned digest to that source.

Limits: 4 KiB request, 256 MiB stored object, 15 minutes of decoded audio, 3,500
segments, one in-flight chord job with no queue, and a 75-second job deadline.
The reported duration must be within 1,000 ms of the decoded duration; cues are
never shifted or stretched to fit. Canonical 22.05 kHz mono PCM16 WAV needs no
FFmpeg conversion; other supported audio is normalized locally to that format.
Temporary source and PCM files are removed when the request ends.

Failures are fixed messages: `401` missing/bad bearer, `503` disabled, `400` bad
request JSON, `413` body/object/decoded-size cap, `422` invalid fields or
unsupported audio, `409` source size/digest/duration mismatch, `429` worker busy
(no queued wait), `408` deadline, and `502` unreadable object or failed/invalid
worker output. The Go client does not forward error bodies, follow redirects, or
send chord requests through HTTP proxies.

## Verify on synthetic audio

From `backend`, run the fixture-backed HTTP and client tests together with the
optional smoke against the installed CLI:

```sh
OMP_TEST_CHORDINO_BIN=/absolute/path/to/chordino \
  go test ./cmd/audio-analyzer ./internal/analyzer -count=1
```

The genuine worker test synthesizes WAV audio in Go and uses an injected object
store. It never needs a music library, external provider, or live bucket.
