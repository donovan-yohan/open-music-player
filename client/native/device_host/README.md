# Dart device handoff: offline verification

`NativeMixRenderer` can hand its **existing** native engine to one native device
consumer. This seam is not wired into app playback, `PlaybackState`, or the queue
controller. The real output host currently targets macOS and Android; no iOS
output implementation, phone runtime or live OS audio qualification is claimed.

## Ownership and failure contract

- Open the renderer with one library that exports **both** `sq_*` and
  `sq_device_*` (production host: `libsoundq_device.dylib` / `.so`).
  `openDevice()` resolves symbols only in that already-loaded library. Mixer-only
  libraries still work offline; attempting device attachment fails symbol lookup.
- `openDevice()` takes no overrides: it passes the renderer's retained sample rate
  and max block size. It attaches **paused** and does not render. Native host sample
  rate bounds are 8000..192000 Hz, stricter than the offline core.
- While attached, `renderOffline` always throws, including while paused or failed.
  A second `openDevice` throws. `startDevice()` / `pauseDevice()` preserve the
  engine cursor. Native callbacks, not Dart callbacks, are the sole consumer.
- `deviceError` is null when healthy/unattached, otherwise a
  `NativeMixDeviceException` with numeric `result` and `nativeCode`. Control
  failures throw the same type with `operation`. These diagnostic values are
  independent native snapshots, not an atomic pair. Failed open throws its
  thread-local diagnostic immediately; no automatic recovery/fallback is added.
- `closeDevice()` only detaches after native `sq_device_close` succeeds. On
  failure it throws and keeps a valid gated handle attached for retry. `close()`
  invokes that barrier **before** marking closed, destroying the engine, or
  freeing any PCM. A failed close leaves the renderer open and PCM retained.
  Retry `close()` or `closeDevice()`; never abandon the handle and destroy it
  elsewhere. Repeated successful closes are no-ops.
- One Dart isolate owns all producer/control operations. Renderer and PCM remain
  isolate-unsendable; no engine/device pointer or mutable native view is public.
  Submission, retirement polling, and PCM preparation may overlap native callback
  consumption. PCM retirement still waits for completed-block acknowledgement and
  all accepted pending/current references; a paused or ended clip is not release.
- Explicit close is required; GC cannot supply the native callback barrier.
  Allocator lookup uses libSystem on Apple and `libc.so` on Android (`libc.so.6`
  on Linux), but this Dart runtime verification was macOS arm64 only.

## Test-only native platform

`-DSQ_DEVICE_FFI_FAKE_ONLY=ON` builds `soundq_device_ffi_fake` instead of any OS
platform target. It links the actual `device_host.cpp`, `device_render.cpp`, and
unchanged mixer core. Its C ABI hooks operate on a private test handle and bounded
256-frame output; **no pointer is returned** and no OS audio frameworks are linked.
The real core's `sq_render` symbol is renamed only in this test target and forwarded
through a test seam that can park an active native host callback before core entry
for at most three seconds. This tests retirement polling with a genuine native
consumer thread and genuine core acknowledgements, not mocked Dart/native output.
No test-hook work, failure injection or forwarding seam is in the production target.

From the repository root, using an existing profile scratch directory:

```sh
export TMPDIR="${TMPDIR:-/tmp}"
build="$(mktemp -d "$TMPDIR/soundq-device-ffi.XXXXXXXX")"
cmake -S client/native/mix_renderer -B "$build/core" -DCMAKE_BUILD_TYPE=Debug
cmake --build "$build/core" -j 2
ctest --test-dir "$build/core" --output-on-failure
cmake -S client/native/device_host -B "$build/fake" \
  -DCMAKE_BUILD_TYPE=Debug -DSQ_DEVICE_FFI_FAKE_ONLY=ON
cmake --build "$build/fake" -j 2
# macOS; on Linux use .so for both paths.
export SOUNDQ_NATIVE_MIX_LIBRARY="$build/core/libsoundq_mix.dylib"
export SOUNDQ_NATIVE_DEVICE_TEST_LIBRARY="$build/fake/libsoundq_device_ffi_fake.dylib"
(cd client && flutter test --no-pub \
  test/native_mix_renderer_test.dart test/native_mix_device_test.dart \
  --reporter expanded)
(cd client && dart analyze lib/core/engine/native_mix_renderer.dart \
  test/native_mix_renderer_test.dart test/native_mix_device_test.dart)
```

`scripts/test client` builds fresh core and fake-platform libraries from its own
checkout, runs core CTest, and exports both exact paths to Flutter. The default
client gate still performs its existing pub-get/full-client checks; focused
commands above intentionally avoid them. Direct tests with missing environment
variables fail with explicit build/setup messages, never skip or substitute mocks.
Do not set the test variable to a production OS host: required test-hook lookup
will fail before any device opens.

The focused suite preserves 12 offline tests and adds 8 device tests covering
sole-consumer handoff, split callback output/cursor continuity, paused silence,
sticky open/start/pause/async errors, missing-symbol offline fallback boundary,
failed-close PCM/engine retention and retry, active-callback retirement polling,
and isolate ownership. No valid OS audio open/start, app integration, install,
latency, audio-focus/background or hardware-route behavior is proved here.

## macOS signed transport ABI

[`include/soundq_transport_device.h`](include/soundq_transport_device.h) is a
separate, typed C ABI in the **same** `libsoundq_device.dylib`. It is an
alternative consumer of the existing HAL host and bounded `Render::output`, not
another AudioUnit implementation or an extension of `sq_device_open`. It calls
the same `transport::Engine::renderOutput` used by the native Android playback
engine, but neither the bridge nor that engine is built into the Android
**device host**. The legacy mixer ABI and callback branch are unchanged.

1. The canonical playback owner supplies a new nonzero lifetime token to
   `sq_transport_create`. Capture the exact occurrence/source identity and use
   a larger generation for each assignment, even if that identity repeats.
   `sq_transport_attach_pcm` copies one finite, normalized interleaved stereo
   Float32 member (up to 192,000 source frames). It starts paused at source
   frame zero. This accepts already-decoded local PCM only; it does not open
   files, resolve occurrences, decode, refill, or authorize originals.
2. Call `sq_transport_open_paused`; quiesce the prior app playback backend
   before `sq_transport_start_output`. Starting the callback does not play the
   source. Wait for the accepted attachment's `completed_structural_sequence`
   and matching source/generation in `sq_transport_snapshot`. For a handoff at
   a nonzero fractional source frame, use one `SEEK_PAUSED`, await its receipt,
   and then issue `PLAY` if the captured intent was playing. Do not publish an
   accepted-but-unrendered cursor as current output.
3. Each structural operation returns a sequence; one structural command may
   await completion. `BUSY` means nothing was admitted: retry only for the
   still-current owner/source/gesture. Top contact uses `TOP_BEGIN`, signed
   `TOP_MOVE` (including explicit zero when stationary), then `TOP_END` or
   `TOP_CANCEL`. One queue entry owns Begin and the zero target. A callback
   before publication continues consuming the old PCM; it never waits on or
   drops a slice for the producer. A playing grab ramps to zero in 128 output
   frames; a paused grab holds the exact parked cursor until moved. No Move
   can overwrite initial zero before the Begin receipt. Subsequent moves may
   coalesce. With no fresh Move, the held deck ramps to zero in 40 ms of
   processed output from the last consumed Move, including the 128-frame ramp.
   Two successive measured Move timestamps can extend that budget, up to 70 ms,
   to bridge adjacent low-speed controller detents. The first or untimed Move
   retains the 40-ms default. This is not a wall-clock/input-age deadline and
   does not end the lease.
   Release restores the prior intent at the current native cursor. A previously
   paused grab parks immediately at the saved pace. A playing grab ramps back
   to the saved pace; for resident PCM that ramp also runs while parked at the
   finite end. Release does not rewind or synthesize natural EOF. No per-event
   `Seek` is needed.
4. Rim uses separate, strictly increasing gesture IDs on the same handle.
   `RIM_STEP` accepts positive, bounded absolute pace; `RIM_RETURN` restores
   the captured base (including non-unity base). A step republishes the same
   immutable window through `publishWindowRate` for immediate, pitch-coupled
   pace. Return ramps to base over 128 output frames at ordinary gain without
   republishing PCM. Neither command changes traversal or synthesizes EOF.
   On a paused FLX4 deck, wheel-side CC21 instead uses a bounded relative
   `SEEK_PAUSED` from the current acknowledged cursor. It stays silent, has no
   gesture, and publishes the ordinary seek traversal after callback completion.
   Top and rim do not overlap; the owner must fence delayed zero/return on
   session, assignment, and gesture lifetime. `PAUSE` is one queue entry that
   stops motion, retires either gesture and settles base pace before the next
   sample. Replacement retires both gesture kinds and keeps old
   bytes until the callback completion receipt. The HAL stays open during a
   transport Pause to publish that receipt.
   `SET_BASE_SPEED` is a separate, gesture-free structural operation for the
   active assignment. The FLX4 tempo fader and Queue DJ's desktop tempo fader
   use a fixed ±16% range (`0.84`–`1.16`). FLX4 uses complete deck-local 14-bit
   CC pairs with exact unity at `0x2000`. While playing it ramps over 128 output frames; while
   paused it applies without advancing the cursor. It changes the base used
   by future top/rim gestures and Pause, without seeking, minting a traversal
   or changing the output epoch. The tempo change is pitch-coupled, not keylock.
5. Read `source_frame` as a signed-motion coordinate and `rendered_frames` as
   monotonic output time; neither substitutes for the other. Structural
   receipt is distinct from Move and from ramp completion, and can lag a newer
   callback snapshot. `playing` includes paused scratch cueing during a lease;
   the saved transport intent takes effect on release. Natural
   EOF belongs to the matching source, generation, traversal, and stream epoch.
   A failed `sq_transport_close` leaves a valid, gated handle and retained PCM;
   retry close before dropping the owner. Successful close drains callbacks and
   nulls the handle. No automatic fallback or route recovery.

In the macOS Queue's DJ view, use **IN** on a loaded deck to mark its current
source frame. Press **OUT** later to repeat that section, then **EXIT** to
continue from the current position. The DDJ-FLX4's unshifted IN and OUT
buttons do the same. These manual marks need no BPM or grid. With neither
mark set, **4 BEAT** (FLX4: **4 BEAT/EXIT**) starts at the most recent
measured beat at or before the deck's accepted cursor and ends four measured
intervals later. It requires the current signed rendition's authenticated
beat markers and optional `sq_transport_loop_range_submit_v1` export, not
a tempo estimate, bar, or phrase. During an acknowledged loop the same
FLX4 button exits; a manual IN alone cannot start a four-beat range. A range
that does not fit the resident window and interpolation guard is not armed. Selected marks reflect the slot's post-block `sq_transport_loop_read_v1`
receipt, not the button press. If IN is set or moved after a controller press,
press OUT again to close the new interval. This discards only the old loop
press, not an independent headphone selection. Leaving the input route drops
queued headphone presses; selections already submitted still settle against
their original receipt. The other deck keeps its own traversal.

**Transport CUE** beside Play works on either loaded deck, by pointer or the
unshifted DDJ-FLX4 deck CUE button. Hold it on a paused deck to hear the
loaded start; release to park back there. On a playing deck it jumps to that
start and keeps playing. This is neither a stored hot pad nor a headphone
selector. The mixer still controls the audible output; a paused audition
alone earns no Played entry and cannot authorize Continue. If the start has
rolled out of memory, the host prepares it without moving either cursor and
commits only while the same press still owns it. An early release cancels
that preparation. The filled CUE indication follows the callback receipt.

Run `ctest --test-dir "$OWNED_BUILD" -R device_transport_cue --output-on-failure`
against an assertion-enabled fake host to exercise both slots and evicted
windows. The no-HAL Swift dispatcher case `flx4-transport-cue` takes the fake
bundle and a directory containing distinct, low-level stereo PCM16 WAVs named
`primary.wav` and `peer.wav` (48 kHz, 500000 frames each). It feeds the real
packet parser and compares the returned stereo against both files. The mounted
Queue pointer/offer case in `test/signed_queue_core_test.dart` separately checks
the Flutter route with controlled channel replies; neither test opens hardware.

The signed-device cases (CTest, including `SQ_DEVICE_FFI_FAKE_ONLY=ON`) invoke
the typed C ABI and the production renderer through the fake platform, with
exact stereo PCM and cursor oracles. They force a callback after the producer
stages the FIFO entry but before it publishes the head, and hold the consumer at
FIFO capture and snapshot publication to distinguish admission, rendering and
retirement. They also cover paused forward/reverse cueing and the stationary
watchdog. They schedule no OS callback and make no device latency, acoustics,
MIDI or Flutter/Queue claims. For a full build, sanitizer, export and Android
exclusion check, run `tests/run_native_checks.py` with an owned output directory
and the local NDK.

### Rolling local file source

1. Capture the authorized immutable local-cache lease for the exact source
   identity/generation. Call `sq_transport_attach_file` with an absolute path
   or `sq_transport_attach_file_fd` with an exclusively owned read-only CLOEXEC
   FD. The FD transfers even on a refusal. The worker opens a path once (no
   final symlinks or nonregular files) and keeps the original FD; neither URI
   resolution nor downloads are part of the API. The caller owns ancestor and
   volume trust and retains the lease until drain. Admission is not readiness.
2. Open/start output as above and service `sq_transport_file_poll` on the same
   serialized control lane, normally every 10 ms, including while paused. The
   prepared result is parked until the output is running; file validation
   failures may be reported before opening output. On `READY`, verify the same
   identity/generation and assignment receipt. `source_frames` divided by
   `source_rate_hz` is the exact source duration, independently of output rate
   or playback speed. For a paused seek, wait for its structural receipt and
   a matching `READY` before issuing Play. Polling may itself submit an
   internal refill while processing a reply; structural sequence comparisons
   for a specific command are `completed >= requested`, not equality forever.
   `READY` does not imply forward audio remains. File `TOP_END`/`TOP_CANCEL`
   at the exact end park at the saved pace immediately. At `source_frame ==
   source_frames`, file `PLAY` returns `BAD_STATE` and no sequence; to play
   again, explicitly seek below the end and await that receipt and `READY`.
   Do not treat a scratch or seek to the endpoint as natural completion.
3. The window spans up to four adjacent 24,000-frame pages, biased in the
   direction of motion; each assignment has eight fixed stereo Float32 slots
   (192,000 source frames total for submitted/current/worker fills, plus the
   portable codec's own bounded scratch). Reuse overlapping immutable pages;
   no callback code reads the file, allocates or takes a lock. A replacement
   that no longer covers both live taps at dequeue leaves the old window
   installed. Both sets stay owned through that attempt's post-block receipt;
   only an installed window changes the acknowledged bounds. While a needed
   interpolation tap is absent the same renderer outputs silence and holds the
   source cursor. `NO_DATA` is about current acknowledged coverage;
   `missing_pcm_frames` counts actual rendering misses; `HELD_ZERO` is the
   intentional stationary scratch state. Refill cannot change rate, traversal,
   or EOF evidence. Decoded page publication, not a timer, admits resumed PCM.
4. `FAILED` carries the original worker status plus the attributable source,
   generation and failed page (or `UINT64_MAX` for open/metadata failure).
   The host queues a pause on a late failure; it will not admit further Play
   on the failed assignment. `detach_file` cancels prepare or submits
   Unassign. Release the caller's lease only on `DRAINED` (FIFO receipt **and**
   actual worker exit/join) or successful host close. A failed HAL close keeps
   both owners. One file at a time, no successor preloading; once a resident
   PCM source has been attached, use a fresh host to switch to file mode.

The first trial caps input at 128 MiB. The portable decoder also recognizes
single-link stereo Ogg Opus and SQP1, but only WAV and generated MP3 are
qualified by this host suite. AAC/M4A, FLAC, URLs, device timing, and actual
app/OS playback are not covered. MP3 uses the vendored dr_mp3 under MIT-0;
its full license and minimp3 CC0 notice are in the pinned
[`dr_mp3.h`](../file_decoder/third_party/dr_mp3.h).

To run the Xcode-independent fake-platform cases with pinned local archives:

```sh
cmake -S client/native/device_host -B "$OWNED_BUILD" \
  -DSQ_DEVICE_FFI_FAKE_ONLY=ON -DSQ_OPUS_ARCHIVE_DIR="$PINNED_CODEC_ARCHIVES"
cmake --build "$OWNED_BUILD" --parallel
ctest --test-dir "$OWNED_BUILD" --output-on-failure
```

The fixtures generate their own WAV and (when FFmpeg passes a short encode and
reference-decode preflight) MP3. They use the actual device ABI, decoder and
renderer; only HAL is replaced. Add `-DSQ_DEVICE_SANITIZE=ON -DSQ_OPUS_SANITIZE=ON` in a fresh
build directory for ASan/UBSan.
