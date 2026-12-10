#!/bin/bash
# Private, offline, no-HAL. Supply a sealed pair and an offline CMake build
# configured from this checkout's device_host with SQ_DEVICE_FFI_FAKE_ONLY=ON.
set -euo pipefail
umask 077
: "${SOUNDQ_STEM_PAIR:?sealed two-source directory required}"
: "${SOUNDQ_STEM_TEST_BUILD:?private fake-only CMake build required}"
: "${TMPDIR:?private scratch directory required}"
client=$(cd "$(dirname "$0")/../.." && pwd -P)
build=$(cd "$SOUNDQ_STEM_TEST_BUILD" && pwd -P)
SOUNDQ_STEM_PAIR=$(cd "$SOUNDQ_STEM_PAIR" && pwd -P)
export SOUNDQ_STEM_PAIR
# Optionally replay separate, already authorized real-worker publications in
# the same mounted stereo test. No inference or version substitution here.
if [[ -n ${SOUNDQ_LEARNED_STEM_PAIR:-} ]]; then
  SOUNDQ_LEARNED_STEM_PAIR=$(cd "$SOUNDQ_LEARNED_STEM_PAIR" && pwd -P)
  export SOUNDQ_LEARNED_STEM_PAIR
fi
python3 - <<'PY'
import hashlib, os, pathlib

def verify(root, names):
    lines = (root / 'SHA256SUMS').read_text().splitlines()
    seal = {name: digest for digest, name in (line.split(None, 1) for line in lines)}
    for name in names:
        if hashlib.sha256((root / name).read_bytes()).hexdigest() != seal[name]:
            raise SystemExit(f'sealed input mismatch: {name}')

roles = ('vocals', 'bass', 'melody', 'kick', 'perc')
members = [f'{role}.opus' for role in (*roles, 'drums')]
files = ['worker.json', 'scoped-route.json', 'source.wav', *members]
inputs = ['route-bindings.json'] + [f'{s}/{name}' for s in 'AB' for name in files]
verify(pathlib.Path(os.environ['SOUNDQ_STEM_PAIR']), inputs)
if learned := os.environ.get('SOUNDQ_LEARNED_STEM_PAIR'):
    oracle = [f'oracle/{s}/{r}.f32' for s in 'AB' for r in roles]
    verify(pathlib.Path(learned), inputs + oracle)
PY
grep -Fxq "CMAKE_HOME_DIRECTORY:INTERNAL=$client/native/device_host" "$build/CMakeCache.txt"
grep -Fxq 'SQ_DEVICE_FFI_FAKE_ONLY:BOOL=ON' "$build/CMakeCache.txt"
if ! grep -Fxq 'FETCHCONTENT_FULLY_DISCONNECTED:BOOL=ON' "$build/CMakeCache.txt"; then
  printf '%s\n' 'Populate the fake-only build from pinned local archives, then reconfigure the same build with -DFETCHCONTENT_FULLY_DISCONNECTED:BOOL=ON (see client/macos/README.md, Optional developer replay).' >&2
  exit 1
fi
work=$(mktemp -d "$TMPDIR/queue-five.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
export TMPDIR="$work" SOUNDQ_STEM_PROBE="$work/probe" SOUNDQ_STEM_OUTPUT="$work/decoded"
export SOUNDQ_STEM_LIBRARY="$build/libsoundq_device_ffi_fake.dylib" FLUTTER_SUPPRESS_ANALYTICS=true
cd "$client"
# No fixture dylib, app flags or injected cohort in the ordinary release app.
export SOUNDQ_STEM_BUNDLE="$client/build/macos/Build/Products/Release/SoundQ.app"
export SOUNDQ_STEM_API="$work/router.test"
codesign --verify --deep --strict "$SOUNDQ_STEM_BUNDLE"
nm -gU "$SOUNDQ_STEM_BUNDLE/Contents/Frameworks/libsoundq_device.dylib" > "$work/exports"
for symbol in sq_opus_decoder_open sq_transport_stem_submit_v1 sq_transport_stem_read_v1 sq_transport_wet_current_v1 sq_transport_wet_enable_v1 sq_transport_wet_disable_v1; do
  grep -Eq " _$symbol$" "$work/exports"
done
if grep -q ' _sq_ffi_test_' "$work/exports"; then exit 1; fi
(cd ../backend && GOPROXY=off GOSUMDB=off go test -tags soundq_stem_replay -c ./internal/api -o "$SOUNDQ_STEM_API")
cmake --build "$build" --target soundq_device_ffi_fake -j4
swiftc -swift-version 5 -warnings-as-errors -D SOUNDQ_SIGNED_QUEUE_NO_HAL_TESTS   -I native/mix_renderer/include -import-objc-header macos/Runner/FLX4TransportABI.h   -module-cache-path "$work/swift-cache" macos/Runner/FLX4TransportControl.swift macos/Runner/QueueMP3Preparation.swift   macos/Runner/SignedQueueTransport.swift macos/tests/signed_queue_qualified_stems.swift -o "$SOUNDQ_STEM_PROBE"
flutter test --no-pub test/fixtures/qualified_signed_stem_pair.dart test/prepared_playback_stem_read_test.dart test/prepared_stem_manifest_test.dart
/usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' "$SOUNDQ_STEM_PROBE" "$SOUNDQ_STEM_LIBRARY" "$SOUNDQ_STEM_PAIR" "$SOUNDQ_STEM_OUTPUT"
/usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' "$SOUNDQ_STEM_PROBE" "$SOUNDQ_STEM_LIBRARY" "$SOUNDQ_STEM_PAIR" "$SOUNDQ_STEM_OUTPUT" --loop-range
if [[ -n ${SOUNDQ_LEARNED_STEM_PAIR:-} ]]; then
  for boundary in --stereo-eof --paused-b-eof --vacated-b-eof --stem-refusal --jog-admission; do
    /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' "$SOUNDQ_STEM_PROBE" "$SOUNDQ_STEM_LIBRARY" "$SOUNDQ_LEARNED_STEM_PAIR" "$SOUNDQ_LEARNED_STEM_PAIR/oracle" "$boundary"
  done
fi
flutter test --no-pub --dart-define=SOUNDQ_STEM_REPLAY=true --reporter=expanded test/signed_queue_core_test.dart --name 'desktop /queue qualified five roles|mounted dual-deck estimated stem callback'
