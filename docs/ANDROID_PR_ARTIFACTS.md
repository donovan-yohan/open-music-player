# Native Android artifacts and recovery

`android/` is the supported Android product. Flutter Android is deprecated.
Flutter web/desktop/shared source and the protected **Client (Flutter)** analyze,
unit-test and native-readback checks remain. No app or user data is removed.

## Download a native artifact

1. Open the PR's **Android Package** workflow run. It runs when native code or the
   build changes. For any other branch, start it from **Actions / Android Package /
   Run workflow**. It only proves the app builds, so check **Native Clients** for
   the same commit's tests and lint.
2. Download `soundq-android-compose-<full-commit-sha>-debug` from **Artifacts**.
3. The application is `app-debug.apk`; `app-debug-androidTest.apk` is only the
   instrumentation test package, not the user application.

Main also runs `nightly-apk`, which uploads the native application as
`soundq-nightly`. Artifacts and test/lint reports are retained for seven days.
Public PR/nightly builds use `https://fixture.invalid/api/v1`. They do not select
private infrastructure and are not usable against a real account. For private
use, rebuild with the approved explicit HTTPS `OMP_API_BASE_URL`, source marker
and build ID using [the native setup](../android/README.md). Do not publish private
endpoint builds or capability-bearing receipts.

## Release a private Android build

`android/version.txt` sets the user-facing version. For each new release, bump
`MAJOR.MINOR.PATCH` in the reviewed change: patch for fixes, minor for compatible
features, major for a breaking change. Reset the lower components when increasing
a higher one. Gradle uses `major * 1,000,000 + minor * 1,000 + patch` as the
Android code (major 1–2099, minor and patch 0–999, no leading zeroes). `1.0.0`
is code 1000000. Settings → About displays both and the source/build identity.
Keep the exact signed APK: a rebuild with the same version is not an update.

The launcher says **SoundQ**. Do not rename `com.soundq.android.dev`: it is the
existing private installation, not a second distribution channel. Debug builds
say **SoundQ Debug**, use `-debug` and code 1. Only debug fixtures accept
`OMP_APPLICATION_ID_SUFFIX`. Do not install CI, nightly or fixture APKs on a
personal device. A release is a private sideload, not a Play Store publication.

From a clean, reviewed checkout, export the [toolchain inputs](../android/README.md)
including `TMPDIR`, `JAVA_HOME` and `ANDROID_HOME`. Install Android command-line
tools (`cmdline-tools/latest/bin/apkanalyzer`) and put the selected JDK and SDK
platform-tools on `PATH`. First run the source gate:

```sh
export OMP_SOURCE_REF="$(git rev-parse HEAD)"
export OMP_BUILD_ID="soundq-$(git rev-parse --short=12 HEAD)"
# Use the approved HTTPS origin plus /api/v1, without credentials or a trailing slash.
: "${OMP_API_BASE_URL:?Set the private API base}"
python3 scripts/android-product preflight
python3 scripts/android-product check
```

The signing operator supplies `OMP_RELEASE_KEYSTORE` (absolute private keystore
path), `OMP_RELEASE_KEY_ALIAS` and `OMP_RELEASE_CERT_SHA256` (the approved
certificate's 64 lowercase hex digits without colons). Keep the key and its
recovery copy outside Git. Use the same key and pinned fingerprint on every
release. `apksigner` reads the keystore password from stdin, not a Gradle
property or command-line argument. Use one password for the key and store.

For a **fresh install**, leave `OMP_RELEASE_LINEAGE` unset. Only the dedicated
release key is needed. This avoids trusting the preview key and supports API 26.

For a **preview upgrade** only, verify the existing code-1 preview's certificate
and trust boundary first. AndroidX declares a signature-protected receiver
permission for this package. Android rejects a rotation that preserves installed
data but cannot retain ownership of that permission. If the original key is
trusted to hold signature permissions, use Build Tools 37 `apksigner rotate`
with that key and the dedicated key. Grant the previous signer only installed
data and permission, not shared UID, rollback or auth. This lets apps signed
with the previous key request signature permissions, so do not use an unknown,
shared or compromised preview key. Preserve the verified binary signing history
outside Git. Set `OMP_RELEASE_LINEAGE` to its absolute path for that upgrade's
build, verification and installation. This uses v3 signing on Android 9+ (API 28).
If the transition is not trusted, stop and keep the original installation.

```sh
# Use a new private path outside the checkout for each release.
: "${OMP_RELEASE_APK:?Choose an absolute output path}"
scripts/dogfood-android build
scripts/dogfood-android verify
```

The build checks the packaged Application, version, release mode, endpoint and
source markers before signing. Verification also checks the certificate and any
selected lineage. No install occurs. Keep the reported SHA-256 with the APK and
source revision. Never upload the private APK or a private receipt to public CI.
The CI-only `python3 scripts/android-product release` target produces an unsigned
APK and does not need signing credentials.

## Install or update

Only after approval of the specific target and APK, select the correct ADB
server with `ADB_SERVER_SOCKET` if needed. Check `adb devices -l` and
`adb -s "$ANDROID_SERIAL" shell am get-current-user`. Keep the device unlocked.
Keep the same API, build identity, APK path, certificate pin and optional lineage.
The keystore is not needed to install a previously verified APK.

```sh
: "${ANDROID_SERIAL:?Select the authorized serial}"
: "${OMP_ANDROID_USER:?Select the numeric Android user}"
: "${OMP_DOGFOOD_EVIDENCE_DIR:?Choose a private directory outside the checkout}"
: "${OMP_RELEASE_SHA256:?Use the approved build digest}"
OMP_ALLOW_ANDROID_INSTALL=1 scripts/dogfood-android install
```

If the package is truly absent, a separately approved first install also needs
`OMP_ALLOW_ANDROID_FRESH=1`. An existing related app blocks a first install.
The only exception is a `.test` package registered as instrumentation with no
launcher. Leave those test packages alone. Building never installs. `install`
requires the separately approved digest and does not choose a device by default.
A matching APK is a no-op. Different bytes must have a higher code and compatible
signing identity. Use a signing history only for the code-1 preview transition,
not for release-to-release updates. First installs forbid replacement: Android
8.0–8.1 do so by default; Android 9 and later require `adb install -R`. Only a
verified predecessor can be updated in place with `-r`. The installer
pulls the resulting APK and checks its digest before recording
`evidence.md`. If interrupted, inspect the installed APK before retrying. Stop on
an unexpected user, package, signing or version mismatch. Never uninstall, clear
data or downgrade. To revert a regression, release the corrected source with a
higher version and the same signer. Verify launch and playback separately.

There is no automatic migration from a different package, including Flutter.
Existing applications and their data stay in place.

## Retained Flutter Android recovery

`client/android/` and shared Flutter source remain in the repository. To recover
an authorized legacy build explicitly, use:

```sh
scripts/build client-flutter-android-legacy
```

Set `OMP_API_BASE_URL`, `OMP_SOURCE_REF` and `OMP_BUILD_ID` explicitly before
that recovery build; it requires Node.js for the retained endpoint validator.
This does not install, migrate or delete anything. Use the original compatible
Flutter signer and explicit approved endpoint/build markers for any separately
authorized legacy update. Flutter Android is no longer selected by PR/nightly,
`scripts/build client`, the default build, or Android dogfood. Supported Flutter
build targets are `client-web` and `client-macos`; shared checks remain
`scripts/lint client` and `scripts/test client`.

## Qualification limits

Native host JNI/codec tests, Android unit tests, lint and APK assembly are the
source/build gate. Mounted UI, authenticated backend/provider behavior, physical
audio, Android Auto/voice and full Flutter parity require separate exact-artifact
evidence. Retaining older scoped evidence is not fresh physical qualification.
Do not run SDK/Gradle on a low-memory backend host just to obtain an artifact;
use CI or an explicitly provisioned build machine.
