#!/bin/bash
# Standalone probe; never builds/launches Runner.app or opens a real endpoint.
set -euo pipefail
candidate=false
browse=false
if [[ $# == 4 && ( $1 == --candidate-no-hal || $1 == --browse-no-hal ) ]]; then
  [[ $1 != --browse-no-hal ]] || browse=true
  candidate=true
  shift
elif [[ $# != 3 || $1 == --candidate-no-hal ]]; then
  printf 'usage: TMPDIR=<caller-owned directory> bash %s <FlutterMacOS.framework parent> <pinned no-HAL bundle> <fixture.wav>\n' "$0" >&2
  printf '   or: TMPDIR=<caller-owned directory> bash %s --candidate-no-hal|--browse-no-hal <FlutterMacOS.framework parent> <candidate-built fake dylib> <dylib SHA-256>\n' "$0" >&2
  exit 2
fi
if [[ ${TMPDIR:-} != /* || ! -d $TMPDIR ]]; then
  printf 'Set TMPDIR to an existing, caller-owned absolute directory.\n' >&2
  exit 2
fi
temp_root=$(cd "$TMPDIR" && pwd -P)
framework=$(cd "$1" && pwd -P)
clt=${SQR_CLT:-/Library/Developer/CommandLineTools}
sdk="$clt/SDKs/MacOSX.sdk"
if ! $candidate; then
  bundle=$(cd "$2" && pwd -P)
  wav=$(cd "$(dirname "$3")" && pwd -P)/$(basename "$3")
  image="$bundle/Contents/Frameworks/libsoundq_device.dylib"
  /usr/bin/shasum -a 256 -c <(printf '%s  %s\n' \
    7fc1bccdf27d955547c964ec4110e5f55c69c12dd3824cf8b767901308e083d2 "$image" \
    abf48329bb7563206c721ec48a2b4e64c4680000c1d4ce0562fcc7e3da1f466c "$wav")
fi
work=$(mktemp -d "${temp_root%/}/soundq-incumbent-output.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
export TMPDIR="$work" MACOSX_DEPLOYMENT_TARGET=11.0
schedules=(seek-last backing-last)
if $candidate; then
  # Supply soundq_device_ffi_fake from this checkout (SQ_DEVICE_FFI_FAKE_ONLY=ON,
  # SQ_DEVICE_TESTS=ON), not a packaged device library or the historical pin.
  if [[ ! $3 =~ ^[0-9a-f]{64}$ || ! -f $2 ]]; then
    printf 'Set the candidate fake dylib and its lowercase SHA-256.\n' >&2
    exit 2
  fi
  bundle="$work/Candidate.bundle"
  image="$bundle/Contents/Frameworks/libsoundq_device.dylib"
  wav="$work/fixture.wav"
  mkdir -p "$(dirname "$image")"
  cp -- "$2" "$image"
  /usr/bin/shasum -a 256 -c <(printf '%s  %s\n' "$3" "$image")
  "$clt/usr/bin/nm" -gU "$image" | grep -E ' [Tt] _sq_ffi_test_callback$' >/dev/null
  python3 - "$bundle/Contents/Info.plist" "$wav" <<'PY'
import plistlib
import struct
import sys
import wave

with open(sys.argv[1], "wb") as f:
    plistlib.dump({"CFBundleIdentifier": "local.soundq.nohal-incumbent-probe",
                   "CFBundlePackageType": "BNDL"}, f)
with wave.open(sys.argv[2], "wb") as f:
    f.setparams((2, 2, 48000, 4096, "NONE", "not compressed"))
    f.writeframes(b"".join(struct.pack("<hh", 3000 + 13 * (n % 127), -4000 + 19 * (n % 113))
                           for n in range(4096)))
PY
  /usr/bin/shasum -a 256 "$image" "$wav"
  if $browse; then
    schedules=(browse)
  else
  schedules+=(one-path live-decks spectral-decks mix-in-A mix-in-B mix-in-muted mix-in-controls)
  python3 - "$work" <<'PY'
import math
from pathlib import Path
import struct
import sys
import wave

root = Path(sys.argv[1])
for side in (0, 1):
    with wave.open(str(root / f"entrance-{side}.wav"), "wb") as f:
        f.setparams((2, 2, 48000, 96000, "NONE", "not compressed"))
        f.writeframes(b"".join(struct.pack("<hh", 1000 + side*4000 + n%349,
                        -3000 + side*1000 - n%179) for n in range(96000)))
for side, hz, frames, tones in [("A", 48000, 96000, (90, 690, 5400)),
                                ("B", 24000, 144000, (5400, 690, 90))]:
    with wave.open(str(root / f"spectral-{side}.wav"), "wb") as f:
        f.setparams((2, 2, hz, frames, "NONE", "not compressed"))
        pcm = bytearray()
        right_gain = 14000 if side == "B" else 23000
        for n in range(frames):
            band = n * 3 // frames
            phase = math.tau * tones[band] * (n - (band * frames + 2) // 3) / hz
            # B is exactly anti-phase; a mono sum erases all its spectral data.
            # A also independently exercises unequal stereo channel levels.
            s = math.sin(phase)
            pcm.extend(struct.pack("<hh", round(14000 * s), round(-right_gain * s)))
        f.writeframes(pcm)
PY
  fi
fi
cd "$(dirname "$0")/.."
plugin=../third_party/just_audio/darwin/just_audio/Sources/just_audio
objects=()
for source in "$plugin"/*.m tests/signed_queue_incumbent_output_probe.m; do
  object="$work/$(basename "$source" .m).o"
  "$clt/usr/bin/clang" -fobjc-arc -fblocks -O1 -Werror -Wno-deprecated-declarations -fmodules \
    -fmodules-cache-path="$work/modules" -isysroot "$sdk" -F "$framework" -I "$plugin/include" \
    -c "$source" -o "$object"
  objects+=("$object")
done
"$clt/usr/bin/swiftc" -j 2 -swift-version 5 -O -warnings-as-errors -sdk "$sdk" \
  -module-cache-path "$work/modules" -I ../native/mix_renderer/include -I "$plugin/include" \
  -F "$framework" -framework FlutterMacOS -framework AVFoundation -Xlinker -rpath -Xlinker "$framework" \
  -import-objc-header tests/signed_queue_incumbent_output_probe.h \
  Runner/FLX4TransportControl.swift Runner/SignedQueueTransport.swift tests/signed_queue_incumbent_output_probe.swift \
  "${objects[@]}" -o "$work/probe"
for schedule in "${schedules[@]}"; do
  input="$wav"
  if [[ $schedule == mix-in-* ]]; then input="$work/entrance-0.wav"; fi
  if [[ $schedule == spectral-decks ]]; then input="$work/spectral-A.wav"; fi
  /usr/bin/sandbox-exec -p "(version 1) (allow default) (deny network*) (deny file-write*) (allow file-write* (subpath \"$work\") (literal \"/dev/null\"))" \
    "$work/probe" "$bundle" "$input" "$schedule"
done
if $candidate && ! $browse && [[ -n ${SQR_WAVEFORM_WIRE_OUT:-} ]]; then
  [[ $SQR_WAVEFORM_WIRE_OUT = /* && ! -e $SQR_WAVEFORM_WIRE_OUT ]]
  mkdir -p "$SQR_WAVEFORM_WIRE_OUT"
  cp "$work"/spectral-{A.wav,B.wav,wire.json} "$SQR_WAVEFORM_WIRE_OUT/"
fi