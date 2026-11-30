# Play Along backend

Play Along returns two independent timelines, both in integer milliseconds from the beginning of the stored source. It does not read or mutate playback state, seek position, queue, speed, BPM, or pitch. The Android Now Playing screen and desktop side panel should use the existing player's selected occurrence and source position, not start their own clocks. A tempo edit changes how quickly the source position advances; it does not rescale stored cue timestamps. If the currently audible pitch differs from the source, untransposed chord names and shapes are not qualified for that playback mode.

## HTTP contract

Both routes require an authenticated Library member for the track; a missing or foreign track returns the same `404`. Responses are `Cache-Control: private, no-store`.

- `GET /api/v1/tracks/{track_id}/play-along` → `track_id`, `source_revision`, `lyric_revision`, `duration_ms`, `lyrics`, `chords`. The plain GET never looks up lyrics or starts a job. Poll it for chord preparation. `POST /api/v1/playback/urls` also returns `sourceRevision` for a qualified immutable download or staged private original when its recorded digest is present and the object size agrees. Legacy job-key downloads still play but do not get a Play Along revision. A timeline can attach only when the revision matches the **descriptor actually admitted by the player**. Use the opaque revision alongside the account, selection, and occurrence identity. An empty/missing revision means unqualified; do not fetch a fresh descriptor and silently attach it to audio already playing. `duration_ms` prefers the probed extent bound to the stored bytes, when available; it is not the live seek clock.
- Add `?lyrics=resolve&source_revision=<active playback revision>` on entering the view or on deliberate retry. `lyrics.status` is `not_requested`, `unavailable` (disabled or ineligible), `retryable` (temporary), `not_found`, `instrumental`, or `ready`. `ready` carries normalized `cues` with provider, provider ID, `match` (`isrc` or `metadata`), `timing` (`line` or `word`), and `lines` with `start_ms`, `end_ms`, `text`, and optional timed `words`. Timed spans may be syllables rather than whole words. AMLL is joined through the verified MusicBrainz recording's ISRC; LRCLIB uses an unambiguous source-duration and metadata match. Neither provider match independently verifies audible alignment. Don't synthesize word boundaries from line lengths. A normal chord poll must not overwrite accepted same-source lyrics with `not_requested`.
- `POST /api/v1/tracks/{track_id}/play-along/chords` with `{"source_revision":"<active playback revision>"}` explicitly requests analysis. `202` means `pending`, not success. Retry a `503 CHORD_WORKER_BUSY` after the returned `Retry-After`; `409 SOURCE_CHANGED` means discard the stale action unless the actual active source has since been replaced by the player. An already-ready chart is returned without re-running the model. Failed/expired attempts can be retried explicitly after a short cooldown. `chords.status` is `not_requested`, `pending`, `ready`, `failed`, or `unavailable`. A ready result has a `chart` with analyzer/version, decoded `duration_ms`, and sorted `segments` (`start_ms`, exclusive `end_ms`, `symbol`). Generated charts are **estimates**. A gap or `N` must not hold the prior chord across silence. Guitar/piano voicings should be local suggestions, not network lookups or artist-transcription claims.

UI rule: a delayed response cannot attach to another selection just because the track ID or duration matches. Recheck the captured account, selected occurrence and source revision at publication. Preserve ready lyrics across passive polls only while `lyric_revision` remains equal; a changed or absent lyric revision must retire the previously accepted cues without discarding a still-current chart. A seek, pause, buffering transition or rate change should change the timeline projection, not issue another backend lookup. During a scrub, show the existing transport's preview position (do not issue repeated seeks); commit through the real player and reconcile to its accepted position. Use the full view only for an unambiguous selected source, not a clock for overlapping voices.

## Flutter desktop transport contract

Open Play Along from the desktop listening transport when it has a qualified
source and room for the dock. The host owns the visit, not the player. Opening
resolves lyrics; the chord job starts only on **Generate chords** (or an
explicit chord retry). Chord polling may retain already accepted same-revision
lyrics, but a same-source buffering and Ready transition does not trigger
another lyric lookup. A route change
(including navigation to DJ), a closed dock, or a retired source invalidates
outstanding actions. A capture proves only the canonical listening route, not
the system audio mix.

The host obtains an `ActivePlayAlongSource?` from `PlaybackState`, compares
captures with `sameLifetime`, and reads the canonical local `sourcePosition`.
Source capture, position ticks, Pause, and seeks do not initiate requests. The
ordinary slider's pointer preview is read-only for the dock. An explicit cue
seek checks the backend extent and admitted voice/queue extents, refuses at EOF
or during another scrub, and rechecks in the canonical command lane. A `true`
result means transport admission, not an audio-device acknowledgement; the
player's existing snapshot still owns the accepted position.

The process-only binding is captured from the account-scoped
`POST /playback/urls` descriptor, through `PlaybackSourceResolver.resolveQueue`
and the selected `MediaItem`/cue into the ordinary timeline. `VoicePool` retains
that binding on its source owner and only qualifies it after the direct resolver
URI is loaded and ready. The Go revision identifies the immutable object key,
stored digest, size and track; it is neither an ETag nor a Library track ID. No
revision is persisted or inferred from queue metadata. Restore and start
recovery must resolve again and actually load that source. URL refresh can
publish new queue metadata without reopening a voice at the same URI; a new
binding cannot qualify that retained old load. Auth lifetime retirement and
assignment/selection replacement retire pending work, including same-track ABA.

The initial scope is a straight, full-source ordinary remote HTTPS queue at
unity speed. Cached/downloaded files, native prepared playback, authored mixes,
overlap, auxiliary click output, and unsupported pitch modes are withheld.
Qualification here is source tracing plus Flutter host fixtures, not a mounted
desktop player or real-song alignment claim.

## Self-hosted opt-in

- `PLAY_ALONG_LYRICS_ENABLED=true` explicitly enables external lookup only for eligible newly ingested YouTube sources with affirmative public visibility from the pinned extractor and a probed playable duration bound to committed bytes. Use the ingested title and artist to corroborate a MusicBrainz candidate, not display fields rewritten by that same match. Unknown or non-public visibility, legacy tracks with no evidence, SoundCloud, private uploads, and globally user-edited metadata are excluded. Per-account overrides are never forwarded. The resolver sends no audio or source URLs and does not durably store lyrics. Check provider/display/caching terms before public rollout.
- For chords, point the API at the existing authenticated internal audio analyzer (`ANALYZER_BASE_URL` and matching `ANALYZER_AUTH_TOKEN`), then set `PLAY_ALONG_CHORDS_VERSION` to its configured detector version. The analyzer needs trusted standalone Chordino and FFmpeg binaries, not scripts or launchers, and an exact `ANALYZER_CHORDINO_VERSION` matching `ANALYZER_CHORDINO_BIN`. Do not use paths writable by the analyzer user. Do not download a model during a job or send tracks to a remote provider. The standard images do not bundle Chordino. In a container, install the binary in the local image or mount it read-only and pass these variables specifically to the analyzer; keep the endpoint inside the trusted stack. Pass the Play Along flags to the API process independently. Removing Library membership fences publication; it does not cancel work already admitted.
- With both opt-ins disabled, authenticated callers see `PLAY_ALONG_DISABLED`. With just one enabled, the other lane is unavailable. No Library-wide scan or work runs by default. Chord artifacts are independent of waveform/beat analysis and scoped to the committed source revision and analyzer version. Expired jobs require an explicit retry; the first attempt is not automatically replayed on restart. The download worker uses single-request conditional creation in object storage, including when retrying a job; its S3-compatible target must support `If-None-Match: *` for `PutObject`.

## Qualification

Run the existing Go 1.25.3 checks against a disposable fixture. The Play Along API test uses the same guarded, attested PostgreSQL fixture as the private Library scope suite. Provider network or Chordino success alone does not close acceptance: compare the real cue sequence against audible landmarks in the exact test cut. For Sakanaction’s “新宝島”, AMLL did not find the studio ISRC, and LRCLIB returned competing word-timed entries around the same duration. The resolver must not choose one just because it has word timing. Do not bundle that recording or its lyrics in tests.

The native Android entry is Now playing → Play Along on a qualified server playback occurrence. The focused `PlayAlongJourneyTest` uses `ProductFixtureRunner` on the dedicated AVD with the app's ordinary picker, dialog, player and native audio path against a synthetic TLS fixture. It covers descriptor ownership, both lanes, chord preparation, scrub preview/cancel/commit, cue seek, playback at the accepted 0.75× listening speed, pause, and return to the same queue and Song/Queue clock choice without reopening the source. It does not assert real-song timing, provider coverage, or live backend deployment. The current UI uses stepped word/syllable emphasis, not continuous fill.
