# macOS runner

Build the local app with `scripts/build client-macos` (Flutter, Xcode and CMake
>=3.22 required). The Runner Xcode phase source-builds the existing
`native/device_host` target, embeds `libsoundq_device.dylib` and codec license
notices, and signs the host using Runner's identity (ad-hoc for local builds).
The library includes mixer, output host and pinned Opus decoder; no Homebrew
codec dylibs or runtime environment overrides are required. Set
`SQ_OPUS_ARCHIVE_DIR` to a directory containing the pinned Xiph archives for an
offline build. `SOUNDQ_NATIVE_DEVICE_LIBRARY` remains an explicit developer
runtime override. It is not needed for the bundled app.

In Queue → DJ, start playback on an eligible deck and choose **Estimated stems**. Tap a role to mute or restore it, or drag horizontally to adjust its level. Choose **Original Mix** to discard the cuts on both decks, even while stems are loading. If **Continue Queue** is deferred, the current cut stays audible and **Original Mix** remains available. Click Continue again when ready; choosing to leave DJ paused or clearing the session still discards the cut. If the control stays disabled, the track still plays normally. Eligibility requires a measured publication for the exact original; common MP3 and AAC inputs do not qualify. See [five-role publication requirements](../../docs/stems5-spec.md#optional-source-clock-observations-for-five-role-publications).

**Optional developer replay:** `client/macos/tests/run_qualified_queue_stems.sh` is not a prerequisite for building SoundQ or running ordinary tests. It uses a local Release build, a disconnected fake-only device-host build (`SOUNDQ_STEM_TEST_BUILD`), and a caller-supplied sealed historical pair (`SOUNDQ_STEM_PAIR`). Set `SOUNDQ_LEARNED_STEM_PAIR` to a separate sealed learned pair to replay the stereo master with unmodified worker manifests and independent decoded role samples. The script checks the declared input files against each corpus’s `SHA256SUMS`; use only a trusted corpus. It performs no inference. Neither corpus, model weights, nor generated audio is distributed here.

From the repository root, point `SOUNDQ_STEM_TEST_BUILD` at a fresh private build directory and `PINNED_CODEC_ARCHIVES` at the local archives named in `client/native/opus_decoder/CMakeLists.txt`. Populate from those hash-checked archives **before** enabling disconnected mode in the same build:

```sh
cmake -S client/native/device_host -B "${SOUNDQ_STEM_TEST_BUILD:?}" \
  -DSQ_DEVICE_FFI_FAKE_ONLY:BOOL=ON -DSQ_OPUS_ARCHIVE_DIR="${PINNED_CODEC_ARCHIVES:?}"
cmake -S client/native/device_host -B "$SOUNDQ_STEM_TEST_BUILD" -DFETCHCONTENT_FULLY_DISCONNECTED:BOOL=ON
```

The current plugins already implement macOS: audio_service (vendored Darwin
source), just_audio/AVPlayer, sqflite_darwin, local_auth_darwin and secure storage.
Do not disable them or substitute another playback owner. audio_session on
macOS only exchanges configuration, so the mobile focus/interruption coordinator
correctly remains mobile-only. Native route failures remain sticky and visible;
physical output/route changes must be qualified separately.

The app is sandboxed with outgoing network permission and loopback-server
permission for just_audio's source proxy. HTTP transport is allowed for explicitly
configured self-hosted/LAN servers. No microphone/input entitlement is needed for
output-only playback.

Local builds have no Apple development identity here. The Data Protection
keychain requires team/application entitlements (-34018 without them), while
adding `keychain-access-groups` makes Xcode refuse ad-hoc signing. The application
therefore uses the OS login keychain through flutter_secure_storage's
`MacOsOptions(useDataProtectionKeyChain: false)` with no shared access group,
synchronization or plaintext fallback. The integration gate writes, independently
reads and deletes a unique noncredential probe. A Developer ID/notarized release
and distribution signing remain separate gates.

`flutter test integration_test/desktop_runtime_test.dart -d macos` exercises the
real plugins, loads (but never plays) a local WAV, verifies embedded FFI exports,
and runs the production entrypoint to login. Flutter's test/driver commands on
this SDK do not support release integration execution, so build the integration
target with `flutter build macos --release
--target=integration_test/desktop_runtime_test.dart` and run its executable with
captured stdout for an additional release-mode smoke; rebuild `lib/main.dart`
afterward to deliver the ordinary app. Neither gate authenticates,
opens the native output device, calls play, or changes production data.
