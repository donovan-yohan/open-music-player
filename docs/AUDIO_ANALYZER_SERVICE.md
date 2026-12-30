# Optional Audio Analyzer Service

The backend can call an out-of-process analyzer after downloaded audio has been stored in object storage. This keeps DSP off Flutter/mobile clients and preserves the existing `track_analysis` contract for queue/library UI.

## Disabled default

The analyzer is disabled unless `ANALYZER_BASE_URL` is set or `ANALYZER_ENABLED=true` is provided. When disabled, the processor does not create `pending` `track_analysis` rows, so imported tracks do not get stuck behind an unavailable analyzer.

## Backend configuration

| Variable | Default | Notes |
| --- | --- | --- |
| `ANALYZER_ENABLED` | `true` when `ANALYZER_BASE_URL` is set, otherwise `false` | Set `false` to force-disable a configured analyzer. |
| `ANALYZER_BASE_URL` | empty | Service root URL. The backend posts to `/analyze` below this root. Example: `http://localhost:18190`. |
| `ANALYZER_AUTH_TOKEN` | empty | Optional bearer token sent in the `Authorization` header. |
| `ANALYZER_TIMEOUT_MS` | `90000` | Per-request timeout. The processor also caps the analysis goroutine at two minutes. |
| `ANALYZER_SOURCE_TIMING_PROOF` | `false` | Backend opt-in for the optional timing receipt. Enable only after upgrading and draining all older analysis result writers. |

The analyzer container also accepts:

| Variable | Default | Notes |
| --- | --- | --- |
| `ANALYZER_MIR_HELPER` | `/app/audio_mir.py` | Python MIR bridge invoked for each stored audio file. |
| `ANALYZER_BEAT_MODEL` | `/app/models/beat_this-final0.ckpt` | Pinned Beat This model used for beat and downbeat inference. |
| `ANALYZER_CONCURRENCY` | `1` | Backend dispatch and service MIR concurrency, clamped to 1-4. Keep at 1 on low-memory hosts. |
| `ANALYZER_SAMPLE_RATE` | `22050` | PCM sample rate used by the waveform pipeline. |
| `ANALYZER_WAVEFORM_HZ` | `80` | Maximum detail waveform frames per second, bounded by the service cap. |
| `ANALYZER_SPECTRAL_LOW_HZ` | `200` | Tunable low/mid crossover in Hz. |
| `ANALYZER_SPECTRAL_HIGH_HZ` | `2000` | Tunable mid/high crossover in Hz. |
| `ANALYZER_SPECTRAL_LOW_WEIGHT` | `1.0` | Perceptual low-channel weight applied before shared normalization. |
| `ANALYZER_SPECTRAL_MID_WEIGHT` | `1.6` | Perceptual mid-channel weight applied before shared normalization. |
| `ANALYZER_SPECTRAL_HIGH_WEIGHT` | `2.8` | Perceptual high-channel weight applied before shared normalization. |

Crossovers and weights are explicit tuning knobs. The shipped
`200 Hz / 2 kHz` and `1.0 / 1.6 / 2.8` defaults favor bass, body, and presence;
`600 Hz / 4 kHz` is the documented Mixxx-style crossover alternative. Change
these only as one analyzer deployment and bump the analyzer provenance when
the defaults change so stored artifacts are rolled forward.

## Optional exact-source timing receipt

`provenance.source_timing_receipt` may accompany a completed analyzer result:

| Field | Version 1 contract |
| --- | --- |
| `version` | `1` |
| `source_sha256` | `sha256:` followed by 64 lowercase hex digits, from the completed local encoded download. |
| `encoded_bytes` | Exact byte count of that download. |
| `source_rate_hz` | Exact native decoded sample rate, not the waveform rate. |
| `source_frames` | Exact number of retained decoded frames per channel. |
| `source_time_origin_frame` | `0`: model timestamp zero means the first retained PCM frame, not a container timestamp or encoder input offset. |

The analyzer only issues the receipt when a bounded native-rate FFmpeg decode and
the actual Beat This input (before downmix/resampling) produce the same complete,
ordered PCM sequence. Equal media durations or equal frame counts do not suffice.
Otherwise ordinary analysis remains available with no receipt. An upgraded
result writer replaces or removes the prior receipt on a successful result.

The backend opts in with the private `X-OpenMusicPlayer-Source-Timing-Budget-Ms`
request header. It sends the remaining milliseconds to the earlier of its HTTP
client timeout and context deadline, minus two seconds. The analyzer starts this
budget on its monotonic clock at request receipt and also reserves two seconds
before its own deadline. The caller's two-second reserve must cover time from
budget calculation to receipt plus proof cleanup and response delivery; this
protocol cannot guarantee delivery under arbitrary transit delays. The ordinary
analysis itself must also finish in time for the caller to receive it.

The backend still sends `X-OpenMusicPlayer-Source-Timing-Deadline-Ms` for older
opt-in workers, whose absolute cutoff still depends on clock synchronization.
An upgraded analyzer only uses that wall-clock cutoff if the budget header is
absent, and clamps legacy authorization to three seconds from request receipt.
Invalid or expired authorization does not start proof. Once ordinary MIR is
ready, both hashes and the independent FFmpeg comparison share at most three
seconds of budget and are canceled at the analyzer's optional cutoff if it
comes first. If proof fails or times out, the analyzer returns the ordinary
result. Older clients and workers can exchange ordinary results without proof.

Roll out the backend result-writer change first, with the flag off, and drain
all old writers before enabling it. Old writers merge provenance and can leave
a previous receipt attached to a replacement result; merely disabling requests
again does not make rolling back those writers safe after receipts exist. Do not
enable during mixed-writer operation or requeue existing rows to enable it.

This is provenance for the analyzer's own timing, not for overrides or timing
from another source. A consumer can only use it on a completed analyzed result
and must independently verify the encoded bytes, decoded extent, and playback
decoder's zero convention. It does not make a beat detector estimate exact.

## Service contract

Request:

```json
{
  "schema_version": 1,
  "track_id": 42,
  "storage_key": "tracks/user/song.wav",
  "source_url": "https://youtu.be/example",
  "source_type": "youtube",
  "duration_ms": 197500,
  "title": "Fixture Song",
  "artist": "Fixture Artist"
}
```

Response (`200`):

```json
{
  "schema_version": 1,
  "summary": {
    "bpm": { "value": 124.0, "confidence": 0.94, "provenance": "beat-this-final0-v1.1.0" },
    "beat_grid": {
      "bpm": 124.0,
      "offset_ms": 320,
      "beats_ms": [320, 804, 1288, 1772],
      "confidence": 0.91,
      "provenance": "beat-this-final0-v1.1.0"
    },
    "downbeats": {
      "positions_ms": [320],
      "confidence": 0.86,
      "provenance": "beat-this-final0-v1.1.0"
    },
    "key": { "value": "A minor", "confidence": 0.82, "provenance": "librosa-cqt-krumhansl-v1" },
    "camelot": { "value": "8A", "confidence": 0.82, "provenance": "librosa-cqt-krumhansl-v1" },
    "energy": { "value": 0.73, "confidence": 0.88, "provenance": "rms_spectral_flux" },
    "loudness": {
      "integrated_lufs": -11.8,
      "short_term_lufs": -9.5,
      "loudness_range_lu": 5.2,
      "confidence": 0.93,
      "provenance": "ebu_r128"
    },
    "true_peak": { "dbtp": -1.2, "confidence": 0.92, "provenance": "true_peak" },
    "waveform": {
      "sample_count": 6,
      "resolutions": [
        { "name": "overview", "samples_per_pixel": 1024, "sample_count": 6, "artifact_ref": "waveforms.overview" },
        { "name": "detail", "samples_per_pixel": 256, "sample_count": 12, "artifact_ref": "waveforms.detail" }
      ],
      "spectral_bands": {
        "low": { "sample_count": 12, "artifact_ref": "spectral_bands.detail.low" },
        "mid": { "sample_count": 12, "artifact_ref": "spectral_bands.detail.mid" },
        "high": { "sample_count": 12, "artifact_ref": "spectral_bands.detail.high" }
      },
      "channels": {
        "channel_set": "bands3-v1",
        "audio_ref": null,
        "sample_count": 12,
        "normalization": { "kind": "shared_peak", "scalar": 2.8 },
        "weights": { "low": 1.0, "mid": 1.6, "high": 2.8 },
        "crossovers_hz": { "low_mid": 200, "mid_high": 2000 },
        "provenance": "librosa-mel-bands-v2",
        "values": {
          "low": {
            "sample_count": 12,
            "artifact_ref": "channels.detail.low",
            "normalization": { "kind": "shared_peak", "scalar": 2.8 },
            "weight": 1.0,
            "provenance": "librosa-mel-bands-v2"
          },
          "mid": {
            "sample_count": 12,
            "artifact_ref": "channels.detail.mid",
            "normalization": { "kind": "shared_peak", "scalar": 2.8 },
            "weight": 1.6,
            "provenance": "librosa-mel-bands-v2"
          },
          "high": {
            "sample_count": 12,
            "artifact_ref": "channels.detail.high",
            "normalization": { "kind": "shared_peak", "scalar": 2.8 },
            "weight": 2.8,
            "provenance": "librosa-mel-bands-v2"
          }
        }
      },
      "confidence": 0.99,
      "provenance": "waveform"
    },
    "transients": { "count": 48, "density_per_second": 1.6, "strongest_ms": [10120, 20180, 30240], "confidence": 0.9 },
    "silence": { "leading_ms": 320, "trailing_ms": 610, "ranges": [{ "start_ms": 0, "end_ms": 320 }], "confidence": 0.97 },
    "intro": { "start_ms": 320, "end_ms": 16000, "confidence": 0.74, "provenance": "sections" },
    "outro": { "start_ms": 180000, "end_ms": 197500, "confidence": 0.69, "provenance": "sections" },
    "sections": [],
    "cue_candidates": [],
    "duration_sanity": { "declared_ms": 197500, "decoded_ms": 197480, "delta_ms": -20, "confidence": 0.99 }
  },
  "artifacts": {
    "source": {
      "storage_key": "tracks/user/song.wav",
      "duration_ms": 197500,
      "fingerprint": "sha256-or-decoder-fingerprint"
    },
    "waveforms": {
      "overview": { "sample_rate_hz": 2, "peaks": [0.0, 0.21, 0.65], "minima": [0.0, -0.18, -0.58], "maxima": [0.0, 0.21, 0.65], "rms": [0.0, 0.14, 0.41] },
      "detail": { "sample_rate_hz": 4, "peaks": [0.0, 0.12, 0.21], "minima": [0.0, -0.10, -0.18], "maxima": [0.0, 0.12, 0.21], "rms": [0.0, 0.08, 0.14] }
    },
    "channels": {
      "channel_set": "bands3-v1",
      "audio_ref": null,
      "normalization": { "kind": "shared_peak", "scalar": 2.8 },
      "provenance": "librosa-mel-bands-v2",
      "overview": {
        "low": [0.0, 0.17, 0.55],
        "mid": [0.0, 0.20, 0.61],
        "high": [0.0, 0.09, 0.23]
      },
      "detail": {
        "low": [0.0, 0.08, 0.17],
        "mid": [0.0, 0.11, 0.20],
        "high": [0.0, 0.04, 0.09]
      }
    },
    "spectral_bands": {
      "overview": {
        "low": [0.0, 0.17, 0.55],
        "mid": [0.0, 0.20, 0.61],
        "high": [0.0, 0.09, 0.23]
      }
    },
    "beat_grid": {
      "beats_ms": [320, 804, 1288, 1772],
      "downbeats_ms": [320]
    },
    "markers": {
      "silence_ranges": [{ "start_ms": 0, "end_ms": 320 }],
      "transients_ms": [10120, 20180, 30240]
    },
    "waveform_resolution": "multi_resolution"
  },
  "provenance": {
    "analyzer": "omp-mir-analyzer",
    "analyzer_version": "2026-07-24-1",
    "model_versions": {
      "tempo": "beat-this-final0-v1.1.0",
      "downbeat": "beat-this-final0-v1.1.0",
      "key": "librosa-cqt-krumhansl-v1",
      "loudness": "loudness-v1",
      "waveform": "spectral-v2",
      "spectral": "librosa-mel-bands-v2"
    }
  }
}
```

The client also accepts `summary_json`, `artifacts_json`, and `provenance_json` field names to match the persistence schema directly.

Analysis rows use these lifecycle states:

- `pending`: queued but not started.
- `analyzing`: the analyzer worker has started.
- `analyzed`: ready for playback, queue, and timeline UI. Mobile clients also accept the public alias `ready`.
- `failed`: analyzer work failed and can be retried by maintenance repair.
- `stale`: a newer analyzer/model/source identity invalidated the stored artifacts, or the backend or analyzer stopped before the song finished. The next backend start queues the row again.
- `unsupported`: the source could not be analyzed.

When an analyzer version or model version changes, backend maintenance marks
older `analyzed` rows as `stale`; playback remains usable because stale
analysis is metadata only, and the repair path re-queues those rows as
`pending` without blocking import/share completion.

### Rolling re-analysis

Deploy the analyzer and backend with the same new analyzer identity. The
backend reads `/health`, marks older rows stale, and drains them in stable
batches of 50. Claim work is bounded to four workers, while actual MIR work
continues to honor `ANALYZER_CONCURRENCY` (keep it at `1` on the low-memory
host). Each row's persisted lifecycle state is the resume checkpoint: a server
restart selects remaining `stale` rows plus abandoned `pending`/`analyzing`
rows, and the idempotent claim prevents duplicate live work.

Each re-analysis reruns the full pipeline, including Beat This inference; the
stateless analyzer does not reuse prior beat results.

Watch the structured `Analyzer version reconciliation completed` log fields
(`marked_stale`, `batches`, `queued`, `skipped`, `failures`). If the analyzer is
temporarily unavailable, reconciliation retries every 30 seconds without
mutating analysis rows. To resume failed/stale rows later in a smaller operator
batch, use the authenticated maintenance endpoint:

```bash
curl -fsS -X POST "$OMP_API_BASE_URL/maintenance/repair" \
  -H "Authorization: Bearer $OMP_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"metadata":false,"analysis":true,"staleAfterMinutes":30,"limit":25}'
```

## Manual correction overrides

Manual DJ corrections are stored in `track_analysis.overrides_json` separately
from analyzer output. Queue/library compact summaries overlay
`overrides_json` on top of `summary_json`, so playback, beat snapping, and BPM
automation consume corrected BPM/downbeats immediately while future analyzer
runs can still refresh waveform/loudness/artifacts.

Update legacy musical corrections with:

```http
PATCH /api/v1/tracks/{track_id}/analysis/overrides
Content-Type: application/json

{
  "expected_revision": 0,
  "overrides": {
    "bpm": { "value": 124.0, "confidence": 1.0 },
    "beat_grid": { "bpm": 124.0, "beats_ms": [120, 604, 1088] },
    "downbeats": { "positions_ms": [120, 2056] },
    "key": { "value": "A minor" },
    "camelot": { "value": "8A" }
  }
}
```

Write manual timing with the canonical v2 object. It keeps tempo, beat-grid
anchor, meter, downbeat phase, and phrase length as independent facts; its
`schema_version` is required and must be `2`.

```json
{
  "expected_revision": 3,
  "overrides": {
    "manual_timing_v2": {
      "schema_version": 2,
      "bpm": 124.0,
      "beat_anchor_ms": 120,
      "beats_per_bar": 4,
      "downbeat_phase_index": 0,
      "phrase_length_bars": 8
    }
  }
}
```

The server stamps `confidence: 1.0`, `provenance: "manual_override"`, a
monotonic `revision`, and `updated_at`. Clients should send `expected_revision`
for normal edits; omitting it is treated as `0` to migrate legacy rows. A stale
revision receives `409 ANALYSIS_OVERRIDE_CONFLICT` rather than silently
overwriting another editor. Sending an empty `overrides` object clears manual
facts while advancing the revision, so current generated analysis is visible
again. Legacy `manual_timing_override` remains accepted and readable for
compatibility, but the server normalizes it to `manual_timing_v2` before it is
stored or returned. Legacy `bpm`, `beat_grid`, and `downbeats` override payloads
also remain readable. Analyzer reruns replace generated summaries/artifacts
without changing the manual document or revision. An override write preserves an
existing `pending` or `analyzing` lifecycle state; the analyzer's normal
`StoreResult` path can then transition the row to `analyzed` while retaining
that manual state.

Generated `summary.meter` and `summary.downbeat_phase` are facts only when the
analyzer provided them. Missing generated facts are explicitly unknown: the
server does not infer a meter or phase from beat spacing, phrase length, or old
downbeat arrays, and emits null-valued facts rather than inventing defaults:

```json
{
  "meter": {
    "beats_per_bar": null,
    "confidence": null,
    "provenance": "tempo-model"
  },
  "downbeat_phase": {
    "index": null,
    "confidence": null,
    "provenance": "tempo-model"
  }
}
```

Responses expose the generated `summary`, the normalized `overrides` document
(with canonical `manual_timing_v2`), and server-owned `effective_timing`.
`effective_timing` is the compatibility projection for consumers that need
resolved BPM, grid, meter, phase, downbeats, phrase length, and override
revision; clients must not persist or construct a competing timing document.
When a manual BPM or anchor changes the grid, the server regenerates effective
beat markers over the existing stored beat span without mutating generated
timestamps. It selects effective downbeats only when both meter and phase are
known; otherwise no downbeats are manufactured. The queue list and selected
timeline clip refresh from this response after a successful CAS update.

## Beat and downbeat click audition

The analysis correction sheet can audition saved or unsaved timing through an
auxiliary click output owned by `PlaybackEngine`. The auditioner follows the
canonical `TimelineClock` and targets one exact `queueItemId`; it does not own a
preview transport. Source-time beat and downbeat markers are projected through
that queue item's `MixClip`, including its rate automation, before the
procedural click track is rendered.

Changing downbeat phase changes only which existing beats are accented. Unknown
meter or downbeat phase produces unaccented beat clicks rather than inferred
downbeats. The procedural output is auxiliary: it does not activate the audio
session, handle interruptions, or become another audio-focus owner.

Click volume and the coarse Bluetooth, wired, speaker, other, or unknown output
offset are device-local settings only. A negative offset renders clicks
earlier; a positive offset renders them later. The offset is applied after
timeline projection and never mutates BPM, beat timestamps, meter, phase, or
any saved analysis payload. On Android, the displayed route is conservatively
inferred from connected outputs because the active media route is unavailable;
the UI therefore keeps the active route explicitly unconfirmed.

## Tempo automation and pitch mode

The timeline model uses reliable BPM metadata to automate playback speed during
overlaps. The outgoing clip ramps from its native BPM toward the incoming BPM,
while the incoming clip starts at the outgoing BPM and ramps back to its native
BPM across the crossfade. Both rates are projections of one shared target-BPM
curve, so their effective BPM must be equal at every point in the overlap, not
only at the start or midpoint. If either clip already has a non-1.0 base rate,
the curve runs from the outgoing clip's effective BPM to the incoming clip's
effective BPM; it does not multiply the shared target independently per deck.
The client solves the transition end against the outgoing clip's
rate-adjusted source duration. Auto-managed gain fades use that same solved
window, so the outgoing deck reaches zero gain exactly when both tempo ramps
reach the incoming target BPM instead of ending early or leaving a silent tail.

Playback voices apply speed and pitch together:

- `pitchMode: preserve` is the default key-lock mode. It keeps the just_audio
  pitch factor at `1.0` while speed changes for BPM matching. On Android,
  just_audio/ExoPlayer treats speed and pitch as independent playback
  parameters, so `1.0` is the compensating key-lock value rather than an
  uncorrected resample.
- `pitchMode: followTempo` is available for vinyl/resample-style behavior. It
  sets the pitch factor to the effective playback rate.

Voices are reset to neutral speed and pitch before release/reuse so a prior
transition cannot leak tuning into the next loaded track. Pitch shifting is
best-effort on unsupported just_audio platforms; Android supports the dogfood
path.

The voice pool caches the last applied speed/pitch pair for each deck and does
not resend unchanged tuning on steady gain/sync ticks. BPM ramps still update
when the effective rate changes, but a stable rate should not churn the audio
backend. Active-deck tuning frames are coalesced and applied concurrently; a
slow platform call on one deck must not serialize the peer deck's BPM update or
resume.

## Beat, downbeat, key, and Camelot analysis

The analyzer uses the MIT-licensed Beat This `final0` model for beat and
downbeat inference. Generated phase is uncalibrated and remains explicitly
unknown; candidate markers are not expanded into a synthetic four-beat phase.
BPM is derived from tracked beat intervals with robust outlier rejection instead
of quantized transient buckets. Generated markers remain display/compatibility
data regardless of confidence: automatic phrase overlap and downbeat snap require
canonical v2 manual timing or explicit legacy manual marker corrections.

Key detection uses librosa's constant-Q chroma over the harmonic signal and
Pearson correlation against the Krumhansl major/minor profiles. The winning
pitch class is converted to Camelot notation by the Go response boundary. Key
confidence reflects both profile fit and separation from the runner-up. Flat or
ambiguous chroma produces no generated key rather than an arbitrary label. BPM,
downbeat, and key summaries are optional: waveform/spectral results still persist
when one of those musical estimates is unavailable. Generated key remains an
estimate, not catalog authority, because commercial databases can also disagree
on harmonically ambiguous recordings.

Decoded PCM duration is the timing authority for waveform bins, beats, and
downbeats. Provider/catalog duration is retained separately for duration-sanity
diagnostics, preventing marker drift when source metadata is slightly wrong.

Spectral channels use librosa mel energy aggregated onto the exact Go-requested
waveform frame count (80 Hz until the existing frame cap applies). Fixed
perceptual weights are applied first, then all three named channels are divided
by one shared peak scalar. This preserves real low/mid/high ratios instead of
making every band independently look full scale. `channels` is the canonical
`bands3-v1` contract; `spectral_bands` is dual-written for one release. Channel
and waveform arrays live only in the per-track `artifacts` object, while
`summary.waveform` carries bounded descriptors and artifact references.

The analyzer image pins PyTorch CPU, Beat This, librosa, and the model checksum,
then runs real model inference against a generated 120 BPM audio fixture.
The normal backend image uses a separate Docker target and does not carry those
MIR dependencies. Reanalysis replaces generated summaries and artifacts while
retaining user-authored `overrides_json` corrections. Backend dispatch is
bounded by the same analyzer concurrency setting before its per-track timeout
starts, so a bulk repair queues locally instead of launching enough model
processes to exhaust memory or timing out behind the service semaphore.

Give the analyzer container 1.5 GiB of memory and two CPUs. A five-minute song
peaks around 820 MiB and takes about a minute. With less memory the kernel can
kill the MIR helper, and with less CPU the request can pass
`ANALYZER_TIMEOUT_MS`. Either way the track is saved as `failed` without a BPM
or key, and it stays that way until `POST /api/v1/maintenance/repair` queues it
again.

## Beat-locked transition defaults

Fresh queue sessions stay contiguous when analysis is missing or low
confidence, and the zero Crossfade setting is an end-to-start join: the
outgoing clip reaches its authored end and the next clip starts there,
whatever tempo or downbeat metadata the analyzer produced. Analysis metadata
never opts a listener into an overlap on its own.

A nonzero Crossfade setting is the explicit opt-in. Above zero, adjacent clips
that both have reliable BPM and downbeat metadata keep the default 16-beat
overlap, bounded between 4s and 12s and never longer than half of either clip.
The incoming clip's first usable downbeat is snapped onto the outgoing downbeat
grid, so the transition starts on a predictable musical boundary before the
playback-rate automation above runs. Untempo'd pairs use the configured
duration instead, capped at half of either clip's selected length.

Queue snapshots written before the zero default was end-to-start still store
that analysis-derived overlap in their auto-managed placements. Applying the
zero default again recognizes those placements as auto-managed and re-derives
them as butt joints instead of keeping an overlap nobody opted into. Explicit
timeline edits and saved mix plans keep their authored placements.

Manual timeline edits still use the same downbeat snap math, and freeform timing
remains available because persisted placements are preserved unless queue
insert/remove/reorder needs to reflow downstream defaults.

The canonical playback session stores the selected transition snap mode. The
timeline's Free, Downbeat, 1 beat, 4 beats, and 16 beats options therefore drive
the same queue timing model used by playback and survive queue snapshot restore;
they are not widget-only display state.

Locked auto layouts and drag commits are refined against the rate-adjusted
timeline model after tempo automation is applied. This closes residual phase
error for trimmed clips whose first usable marker lands inside a BPM ramp. The
refinement is bounded by overlap and snap tolerance; explicit freeform/bypass
placements are preserved unchanged.

## Transition diagnostics

Timeline overlap bands classify each crossfade with the same metadata consumed
by playback: reliable BPM, downbeat positions, and Camelot key. The client shows
compact labels for beat-locked overlaps, low-confidence/missing BPM, missing or
offset downbeats, large BPM pulls, and harmonic key clashes. Those warnings are
advisory UI only, but they make analyzer or manual-correction problems visible
before the user hears a broken transition.

## Failure modes

- `415 Unsupported Media Type` or `422 Unprocessable Entity` marks analysis `unsupported`.
- Other non-2xx responses, timeouts, malformed JSON, or missing summaries mark analysis `failed`.
- A backend shutdown, or an analyzer that drops the connection before answering, marks analysis `stale`. Each backend start queues the song at most once. Private imports recover through their own claims and are marked `failed`.
- Import/share completion is not blocked by analyzer work; analysis runs asynchronously after storage and library insertion.
