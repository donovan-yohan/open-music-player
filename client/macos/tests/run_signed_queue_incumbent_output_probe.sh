#!/bin/bash
# Standalone probe; never builds/launches Runner.app or opens a real endpoint.
set -euo pipefail
if [[ $# != 3 ]]; then
  printf 'usage: TMPDIR=<caller-owned directory> bash %s <FlutterMacOS.framework parent> <pinned no-HAL bundle> <fixture.wav>\n' "$0" >&2
  exit 2
fi
if [[ ${TMPDIR:-} != /* || ! -d $TMPDIR ]]; then
  printf 'Set TMPDIR to an existing, caller-owned absolute directory.\n' >&2
  exit 2
fi
temp_root=$(cd "$TMPDIR" && pwd -P)
framework=$(cd "$1" && pwd -P)
bundle=$(cd "$2" && pwd -P)
wav=$(cd "$(dirname "$3")" && pwd -P)/$(basename "$3")
image="$bundle/Contents/Frameworks/libsoundq_device.dylib"
/usr/bin/shasum -a 256 -c <(printf '%s  %s\n' \
  7fc1bccdf27d955547c964ec4110e5f55c69c12dd3824cf8b767901308e083d2 "$image" \
  abf48329bb7563206c721ec48a2b4e64c4680000c1d4ce0562fcc7e3da1f466c "$wav")

clt=${SQR_CLT:-/Library/Developer/CommandLineTools}
sdk="$clt/SDKs/MacOSX.sdk"
work=$(mktemp -d "${temp_root%/}/soundq-incumbent-output.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
cd "$(dirname "$0")/.."
export TMPDIR="$work" MACOSX_DEPLOYMENT_TARGET=11.0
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
for schedule in seek-last backing-last; do
  /usr/bin/sandbox-exec -p "(version 1) (allow default) (deny network*) (deny file-write*) (allow file-write* (subpath \"$work\") (literal \"/dev/null\"))" \
    "$work/probe" "$bundle" "$wav" "$schedule"
done
