#!/usr/bin/env python3
"""Fast publication/tooling regressions. No SDK, account or installed app needed."""
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SCAN = runpy.run_path(str(ROOT / "scripts/check-native-payload.py"))
CYCLE = runpy.run_path(str(ROOT / "scripts/agentic-cycle"))
PROBE = runpy.run_path(str(ROOT / "android/scripts/host_probe.py"))


class NativePublicationTest(unittest.TestCase):
    def test_private_payload_patterns_and_portable_controls(self):
        for value in ("/Users/example/project", "/home/example/build", r"C:\Users\example\source",
                      "$HOME/.hermes/profiles/example/cache", "/opt/homebrew/bin/kotlinc"):
            with self.subTest(value=value):
                self.assertTrue(SCAN["violations"](value))
        self.assertEqual([], SCAN["violations"]('Path(os.environ["TMPDIR"]); android/design-input/tokens'))

    def test_explicit_host_probe_paths_fail_closed(self):
        with patch.dict(os.environ, {}, clear=True), self.assertRaises(SystemExit):
            PROBE["scratch_root"]()
        with tempfile.TemporaryDirectory(dir=os.environ["TMPDIR"]) as directory:
            root = Path(directory)
            alias = root / "alias"
            alias.symlink_to(root, target_is_directory=True)
            for value in ("relative", str(root / "missing"), str(alias)):
                with patch.dict(os.environ, TMPDIR=value), self.assertRaises(SystemExit):
                    PROBE["scratch_root"]()
            with patch.dict(os.environ, TMPDIR=str(root)):
                self.assertEqual(root, PROBE["scratch_root"]())
            with patch.dict(os.environ, GRADLE_USER_HOME=str(root)), self.assertRaises(SystemExit):
                PROBE["gradle_cache"]()
            with patch.dict(os.environ, KOTLIN_HOME=str(root)), self.assertRaises(SystemExit):
                PROBE["kotlin_plugin"]("kotlinx-serialization-compiler-plugin.jar")

    def test_compose_routes_to_compose_gates_and_never_flutter_install(self):
        paths = ["android/app/src/main/kotlin/com/soundq/android/product/ProductApp.kt"]
        self.assertEqual({"android-product"}, CYCLE["components_for"](paths))
        self.assertEqual("mobile-audio-device", CYCLE["risk_tier"](paths))
        gates, manual = CYCLE["plan_gates"]({"android-product"}, True, False, True, True)
        commands = [gate.command for gate in gates]
        for command in (("scripts/test", "android-product"), ("scripts/lint", "android-product"), ("scripts/build", "android-product")):
            self.assertIn(command, commands)
        self.assertFalse(any(cmd[0] == "scripts/dogfood-android" for cmd in commands))
        self.assertIn(("scripts/dogfood-android", "install"), [gate.command for gate in manual])
        self.assertTrue(any("Compose runtime" in gate.name for gate in manual))
        self.assertEqual({"client", "android-product"}, CYCLE["components_for"](["client/native/transport/CMakeLists.txt"]))
        self.assertEqual({"native"}, CYCLE["components_for"](["native/android/app/build.gradle.kts"]))

    def test_wire_payload_hashes_are_exact_and_complete(self):
        root = ROOT / "android/app/src/test/resources/catalog-resolution"
        hashes = json.loads((root / "wire-hashes.json").read_text())
        actual = {p.name for p in root.glob("*.json")} - {"wire-hashes.json"}
        self.assertEqual(9, len(hashes))
        self.assertEqual(actual, set(hashes))
        for name, digest in hashes.items():
            self.assertEqual(digest, hashlib.sha256((root / name).read_bytes()).hexdigest(), name)

    def test_appearance_publication_preserves_historical_hashes(self):
        root = ROOT / "android/design-input/appearance-w9"
        provenance = json.loads((root / "provenance.json").read_text())
        source = json.loads((root / "MANIFEST.json").read_text())
        self.assertEqual(source["files"]["INPUTS.json"]["sha256"], provenance["publicationTransforms"]["INPUTS.json"]["sourceSha256"])
        transform = provenance["publicationTransforms"]["INPUTS.json"]
        self.assertEqual("55c913b7f113ad22caa23f4306e865f20c3bbbb11f041dc317d72e1bbe243507", transform["sourceSha256"])
        self.assertEqual(provenance["releaseManifestSha256"], hashlib.sha256((root / "MANIFEST.json").read_bytes()).hexdigest())
        self.assertNotEqual(transform["sourceSha256"], provenance["files"]["INPUTS.json"])
        for name, digest in provenance["files"].items():
            self.assertEqual(digest, hashlib.sha256((root / name).read_bytes()).hexdigest(), name)

    def test_secret_scan_exceptions_are_exact_negative_fixtures(self):
        harness = runpy.run_path(str(ROOT / "scripts/agentic-harness"))
        for name, digest in harness["SECRET_SCAN_FIXTURES"].items():
            lines = (ROOT / name).read_text().splitlines()
            line = next(line for line in lines if hashlib.sha256(line.encode()).hexdigest() == digest)
            self.assertTrue(harness["secret_scan_fixture"](name, line))
            self.assertFalse(harness["secret_scan_fixture"]("different-file.kt", line))
            self.assertFalse(harness["secret_scan_fixture"](name, line + " changed"))

    def test_payload_refuses_local_config_and_generated_files_without_reading(self):
        import contextlib
        import io
        with tempfile.TemporaryDirectory(dir=os.environ["TMPDIR"]) as directory:
            root = Path(directory)
            names = ["android/local.properties", "android/.env", "android/release.jks",
                     "android/app/build/private.txt", "android/link.txt", "android/ok.txt"]
            for name in names[:-2]:
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("SYNTHETIC-MUST-NOT-BE-READ")
            (root / "android/link.txt").symlink_to(root / "android/local.properties")
            (root / "android/ok.txt").write_text("portable source")
            module = runpy.run_path(str(ROOT / "scripts/check-native-payload.py"))
            module["main"].__globals__["ROOT"] = root
            output = io.StringIO()
            with patch("subprocess.check_output", return_value=("\0".join(names) + "\0").encode()), \
                    patch.object(Path, "read_bytes", autospec=True, side_effect=lambda p: b"portable source" if p.name == "ok.txt" else self.fail("opened prohibited payload")), \
                    contextlib.redirect_stdout(output):
                self.assertEqual(1, module["main"]())
            result = json.loads(output.getvalue())
            self.assertEqual(5, len(result["findings"]))
            self.assertEqual(1, result["textFilesScanned"])
            self.assertNotIn("SYNTHETIC-MUST-NOT-BE-READ", output.getvalue())

    def test_asset_inventory_and_publication_guide_are_complete(self):
        root = ROOT / "android/app/src/androidTest/assets"
        inventory = json.loads((ROOT / "android/docs/test-assets.json").read_text())["files"]
        actual = {p.relative_to(root).as_posix() for p in root.rglob("*") if p.is_file()}
        self.assertEqual(actual, set(inventory))
        for name, entry in inventory.items():
            payload = (root / name).read_bytes()
            self.assertEqual(entry["sha256"], hashlib.sha256(payload).hexdigest(), name)
            self.assertEqual(entry["bytes"], len(payload), name)
        guide = ROOT / "android/docs/PUBLICATION.md"
        self.assertTrue(guide.is_file())
        self.assertIn("not audio-runtime qualification", guide.read_text())

    def test_android_artifacts_never_select_deprecated_flutter_product(self):
        ci = (ROOT / ".github/workflows/ci.yml").read_text()
        flutter_jobs = {
            "client-vm": "scripts/test client-shard ",
            "client-contracts": "scripts/lint client",
            "client-web": "scripts/build client-web",
            "client": "scripts/ci_flutter.py merge",
        }
        for job, command in flutter_jobs.items():
            with self.subTest(job=job):
                match = re.search(rf"(?ms)^  {job}:\n(.*?)(?=^  [\w-]+:\n|\Z)", ci)
                if match is None:
                    self.fail(f"missing Flutter CI job {job}")
                body = match[1]
                self.assertIn(command, body)
                for deprecated in ("flutter-apk", "Build debug APK", "flutter build apk", "client-flutter-android-legacy"):
                    self.assertNotIn(deprecated, body)
                if job == "client":
                    self.assertIn("name: Client (Flutter)", body)
                    needs = re.search(r"(?m)^    needs: \[(.+)\]$", body)
                    if needs is None:
                        self.fail("Flutter required check has no lane dependencies")
                    self.assertTrue(set(flutter_jobs) - {"client"} <= set(needs[1].split(", ")))
        nightly = (ROOT / ".github/workflows/nightly-apk.yml").read_text()
        self.assertIn("scripts/android-product check", nightly)
        self.assertIn("https://fixture.invalid/api/v1", nightly)
        self.assertIn("android/app/build/outputs/apk/debug/app-debug.apk", nightly)
        self.assertNotIn("flutter-action", nightly)
        self.assertNotIn("OMP_NIGHTLY_API_BASE_URL", nightly)
        self.assertNotIn("gh api -X DELETE", nightly)
        for name in ("native-clients.yml", "nightly-apk.yml"):
            workflow = (ROOT / ".github/workflows" / name).read_text()
            self.assertIn("packages: platform-tools", workflow)
            self.assertLess(workflow.index("Prepare private build directories"),
                            workflow.index("actions/setup-java@v4"))
            self.assertIn('export PATH="$ANDROID_HOME/cmake/3.22.1/bin:$PATH"', workflow)

    def test_nightly_uses_verified_compose_staging_without_pr_publication(self):
        workflows = ROOT / ".github/workflows"
        nightly = (workflows / "nightly-apk.yml").read_text()
        native = (workflows / "native-clients.yml").read_text()

        def step(workflow, name):
            match = re.search(rf"(?m)^      - name: {re.escape(name)}\n((?:        .*\n)+)", workflow)
            if match is None:
                self.fail(f"missing workflow step: {name}")
            return [line for line in match[1].splitlines() if not line.lstrip().startswith("#")]

        acquire = "Acquire verified Compose Robolectric dependencies"
        lookup = "Look up Compose Robolectric cache"
        restore = "Restore Compose Robolectric cache"
        save = "Save verified Compose Robolectric cache"
        self.assertEqual(step(native, acquire), step(nightly, acquire))
        consume = "Test the Compose product"
        options = [re.search(r"android-product \w+ (.+)", "\n".join(step(workflow, name)))[1]
                   for workflow, name in ((native, consume), (nightly, "Check native Android product"))]
        self.assertEqual(*options)
        # The build cache only helps when main compiles in the same values as a pull request.
        check = "\n".join(step(nightly, "Check native Android product"))
        for name in ("OMP_SOURCE_REF", "OMP_BUILD_ID"):
            self.assertEqual(re.search(rf"{name}: (.+)", native)[1], re.search(rf"{name}: (.+)", check)[1])
        self.assertEqual(step(native, restore), step(nightly, restore))
        self.assertEqual(step(native, lookup), step(nightly, lookup))
        # Pull requests only read the shared cache. Main writes it.
        self.assertNotIn(save, native)
        for workflow, order in ((native, (lookup, restore, acquire, consume)),
                                (nightly, (lookup, restore, acquire, save, "Check native Android product"))):
            positions = [workflow.index(name) for name in order]
            self.assertEqual(sorted(positions), positions)
        restore_step = "\n".join(step(nightly, restore))
        lookup_step = "\n".join(step(nightly, lookup))
        acquire_step = "\n".join(step(nightly, acquire))
        save_step = "\n".join(step(nightly, save))
        cache_path = "path: ${{ runner.temp }}/compose-robolectric-cache"
        self.assertIn(cache_path, restore_step)
        self.assertIn(cache_path, save_step)
        self.assertIn(cache_path, lookup_step)
        self.assertIn("hashFiles('android/ci/compose_robolectric.py')", lookup_step)
        self.assertIn("lookup-only: true", lookup_step)
        self.assertNotIn("restore-keys:", lookup_step + restore_step)
        self.assertIn("if: steps.compose-robolectric-lookup.outputs.cache-hit == 'true'", restore_step)
        self.assertIn("fail-on-cache-miss: true", restore_step)
        self.assertIn("COMPOSE_CACHE_KEY: ${{ steps.compose-robolectric-lookup.outputs.cache-primary-key }}", acquire_step)
        self.assertIn("COMPOSE_CACHE_LOOKUP: ${{ steps.compose-robolectric-lookup.outputs.cache-hit }}", acquire_step)
        self.assertIn("COMPOSE_CACHE_RESTORED: ${{ steps.compose-robolectric-restore.outputs.cache-hit }}", acquire_step)
        self.assertIn("github.ref == 'refs/heads/main' && steps.compose-robolectric.outcome == 'success' && steps.compose-robolectric-lookup.outputs.cache-hit == ''", save_step)
        for text in (restore_step, save_step):
            self.assertIn("key: ${{ steps.compose-robolectric-lookup.outputs.cache-primary-key }}", text)
        self.assertNotRegex(nightly, r"(?m)^  pull_request(?:_target)?:")
        # The existing PR job validates nightly registration, not nightly publication.
        self.assertRegex(native, r"(?m)^  pull_request:\n    paths:.*'\.github/workflows/nightly-apk\.yml'")
        self.assertIn("python3 -B scripts/test-native-publication.py",
                      "\n".join(step(native, "Check native publication tooling")))

    def test_default_android_build_routes_to_compose(self):
        import subprocess
        with tempfile.TemporaryDirectory(dir=os.environ["TMPDIR"]) as directory:
            root = Path(directory)
            recorder = root / "python3"
            recorder.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$RECORDED_ARGS"\n')
            recorder.chmod(0o755)
            output = root / "args.txt"
            env = dict(os.environ, PATH=str(root) + ":" + os.environ["PATH"],
                       RECORDED_ARGS=str(output), OMP_API_BASE_URL="https://fixture.invalid/api/v1")
            result = subprocess.run(["bash", str(ROOT / "scripts/build"), "client"], env=env, capture_output=True, text=True)
            self.assertEqual(0, result.returncode, result.stderr)
            recorded = output.read_text().splitlines()
            self.assertEqual(str(ROOT / "scripts/android-product"), recorded[0])
            self.assertEqual("build", recorded[1])
            # Recovery stays explicit and forwards only caller-selected build inputs.
            flutter = root / "flutter"
            flutter.write_text('#!/bin/sh\nprintf "%s\\n" "$@" >> "$RECORDED_ARGS"\n')
            flutter.chmod(0o755)
            output.unlink()
            legacy_env = dict(env, OMP_SOURCE_REF="synthetic-recovery", OMP_BUILD_ID="synthetic-recovery")
            result = subprocess.run(["bash", str(ROOT / "scripts/build"), "client-flutter-android-legacy"],
                                    env=legacy_env, capture_output=True, text=True)
            self.assertEqual(0, result.returncode, result.stderr)
            recorded = output.read_text().splitlines()
            self.assertIn("apk", recorded)
            self.assertIn("--dart-define=OMP_API_BASE_URL=https://fixture.invalid/api/v1", recorded)
            self.assertIn("--dart-define=OMP_SOURCE_REF=synthetic-recovery", recorded)
            self.assertNotIn(str(ROOT / "scripts/android-product"), recorded)

    def test_private_build_refuses_fixture_server_before_compilation(self):
        import subprocess
        env = dict(os.environ, OMP_API_BASE_URL="https://fixture.invalid/api/v1",
                   OMP_SOURCE_REF="1" * 40, OMP_BUILD_ID="test")
        result = subprocess.run([str(ROOT / "scripts/dogfood-android"), "build"],
                                env=env, capture_output=True, text=True)
        self.assertNotEqual(0, result.returncode)
        self.assertIn("OMP_API_BASE_URL", result.stderr)

    def test_dogfood_never_installs_without_explicit_native_target(self):
        import subprocess
        env = dict(os.environ, OMP_API_BASE_URL="https://fixture.invalid/api/v1")
        env.pop("ANDROID_SERIAL", None)
        result = subprocess.run(["bash", str(ROOT / "scripts/dogfood-android"), "install"],
                                env=env, capture_output=True, text=True)
        self.assertNotEqual(0, result.returncode)
        self.assertIn("ANDROID_SERIAL", result.stderr)

    def test_dogfood_selects_release_not_debug(self):
        import subprocess
        with tempfile.TemporaryDirectory(dir=os.environ['TMPDIR']) as temp:
            root = Path(temp)
            script = root / 'python3'
            script.write_text('#!/bin/sh\nprintf "%s\\n" "$@"\n')
            script.chmod(0o755)
            env = dict(os.environ, PATH=str(root) + ':' + os.environ['PATH'])
            actual = subprocess.check_output([ROOT / 'scripts/dogfood-android', 'build'], env=env, text=True)
            self.assertEqual(['-B', str(ROOT / 'android/scripts/release.py'), 'build'], actual.splitlines())

    def test_release_actions_do_not_approve_their_own_output(self):
        import subprocess
        main = runpy.run_path(str(ROOT / 'android/scripts/release.py'))['main']
        calls = []
        with patch.dict(os.environ, {}, clear=True), patch.dict(main.__globals__,
                private_inputs=lambda: 'candidate.apk',
                build=lambda apk: calls.append(('build', apk)) or 'just-built',
                verify=lambda apk: calls.append(('verify', apk)),
                install=lambda apk, sha: calls.append(('install', apk, sha))):
            for action in ('build', 'verify'):
                main(action)
            self.assertEqual([('build', 'candidate.apk'), ('verify', 'candidate.apk')], calls)
            calls.clear()
            with self.assertRaisesRegex(SystemExit, 'OMP_RELEASE_SHA256'):
                main('install')
            with self.assertRaisesRegex(SystemExit, 'Unsupported'):
                main('all')
            self.assertEqual([], calls)
            os.environ['OMP_RELEASE_SHA256'] = '1' * 64
            main('install')
            self.assertEqual([('install', 'candidate.apk', '1' * 64)], calls)
        # The wrapper must also reject the old combined command before invoking Python.
        with tempfile.TemporaryDirectory(dir=os.environ['TMPDIR']) as temp:
            shim = Path(temp) / 'python3'
            shim.write_text('#!/bin/sh\nexit 77\n')
            shim.chmod(0o755)
            result = subprocess.run([ROOT / 'scripts/dogfood-android', 'all'], capture_output=True,
                                    env=dict(PATH=temp + ':' + os.environ['PATH'],
                                             ANDROID_SERIAL='synthetic-only', OMP_ALLOW_ANDROID_INSTALL='1'))
            self.assertEqual(2, result.returncode)
            self.assertIn(b'usage:', result.stderr)

    def test_private_install_requires_exact_signer_or_authorized_rotation_and_version(self):
        # Drive the real installation decision without granting access to any device.
        from xml.etree import ElementTree
        release = runpy.run_path(str(ROOT / 'android/scripts/release.py'))
        install = release['install']
        with tempfile.TemporaryDirectory(dir=os.environ['TMPDIR']) as temp:
            root = Path(temp)
            package = 'com.soundq.android.dev'
            new = root / 'signed.apk'
            new.write_bytes(b'approved release')
            digest = release['sha'](new)
            env = dict(TMPDIR=temp, ANDROID_SERIAL='synthetic-only', OMP_ANDROID_USER='0',
                       OMP_ALLOW_ANDROID_INSTALL='1', OMP_DOGFOOD_EVIDENCE_DIR=str(root / 'receipts'))
            for scenario, cert, code, expected in [
                ('incompatible', 'other', 1, 'Signer mismatch'),
                ('same code, different bytes', 'stable', 1000000, 'Bump'),
                ('downgrade', 'stable', 1000001, 'Bump'),
                ('retired signer on a later version', 'old', 100, 'Signer mismatch'),
                ('opaque', 'old', 1, 'not readable'),
                ('other user', 'old', 1, 'current user'),
                ('locked', 'old', 1, 'Unlock'),
                ('package changed', 'old', 1, 'Package changed'),
                ('wrong digest', 'old', 1, 'SHA256 mismatch'),
                ('readback mismatch', 'old', 1, 'Installed bytes differ'),
                ('same bytes', 'stable', 1000000, None),
                ('rotation', 'old', 1, None),
                ('introduce preview trust', 'stable', 999999, 'signing history'),
                ('plain over preview', 'old', 1, 'Signer mismatch'),
                ('upgrade', 'stable', 999999, None),
                ('fresh', None, 0, None),
                ('fresh API 26', None, 0, None),
                ('fresh API 27', None, 0, None),
                ('fresh API 28', None, 0, None),
                ('fresh API 32', None, 0, None),
                ('legacy retained metadata', None, 0, 'not readable'),
                ('legacy truncated metadata', None, 0, 'not readable'),
                ('legacy wrong package', None, 0, 'not readable'),
                ('fresh changed API', None, 0, 'changed'),
                ('fresh unsupported API', None, 0, 'Android API'),
                ('fresh unknown API', None, 0, 'Android API'),
                ('fresh not approved', None, 0, 'first install'),
                ('fresh with legacy trust', None, 0, 'without a signing history'),
                ('competing app', None, 0, 'already exists'),
                ('only instrumentation', None, 0, None),
                ('test suffix alone', None, 0, 'already exists'),
                ('instrumentation with launcher', None, 0, 'already exists'),
                ('unknown launcher state', None, 0, 'already exists'),
                ('app alongside tests', None, 0, 'already exists'),
                ('another profile', 'stable', 1, 'other profiles'),
            ]:
                with self.subTest(scenario=scenario):
                    env['OMP_ALLOW_ANDROID_FRESH'] = '0' if scenario == 'fresh not approved' else '1'
                    before = new.read_bytes() if scenario == 'same bytes' else b'previous'
                    device_bytes = [before]
                    calls = []
                    installs = []
                    def device(*args, **kwargs):
                        calls.append(args)
                        if args == ('get-state',): return 'device'
                        if args == ('shell', 'getprop', 'ro.build.version.sdk'):
                            if scenario.startswith('fresh API '): return scenario.split()[-1]
                            if scenario.startswith('legacy '): return '26'
                            if scenario == 'fresh changed API' and calls.count(args) == 1: return '27'
                            return {'fresh unsupported API': '25', 'fresh unknown API': ''}.get(scenario, '37')
                        if args == ('shell', 'am', 'get-current-user'):
                            return '10' if scenario == 'other user' else '0'
                        if args == ('shell', 'dumpsys', 'window', 'policy'):
                            return 'showing=true' if scenario == 'locked' else 'showing=false'
                        if args == ('shell', 'pm', 'path', '--user', '0', package):
                            if not installs and (scenario == 'opaque' or cert is None): return ''
                            if scenario == 'package changed' and calls.count(args) > 1: return 'package:/changed/base.apk'
                            return 'package:/fixture/base.apk'
                        if args == ('devices', '-l'):
                            return 'List of devices attached\nsynthetic-only device model:Example'
                        if args == ('shell', 'dumpsys', 'package', package):
                            if scenario == 'opaque': return 'pkg=null'
                            if not installs and scenario.startswith(('fresh API ', 'legacy ')):
                                missing = '  Unable to find package: ' + package
                                report = ('Package Changes:\n  Sequence number=1\n  User 0:\n'
                                          '    seq=0, package=other.app\n\nDexopt state:\n' + missing +
                                          '\n\nCompiler stats:\n' + missing)
                                if scenario == 'legacy retained metadata': return 'pkg=null\n' + report
                                if scenario == 'legacy truncated metadata': return report.split('Compiler stats:')[0]
                                if scenario == 'legacy wrong package': return report.replace(package, 'other.app', 1)
                                return report
                            if cert is None and not installs: return 'Unable to find package: ' + package
                            if scenario == 'another profile': return 'User 0: installed=true\nUser 10: installed=true'
                            return 'User 0: installed=true hidden=false'
                        if args == ('shell', 'pm', 'list', 'packages', '-u', '--user', '0'):
                            if scenario == 'competing app': return 'package:com.soundq.nativepreview'
                            if scenario in ('fresh', 'fresh not approved', 'fresh with legacy trust'): return 'package:other.app'
                            inventory = 'package:com.soundq.android.dev.test\npackage:com.soundq.designsystem.test'
                            if scenario == 'app alongside tests': inventory += '\npackage:com.openmusicplayer.app'
                            return inventory
                        if args == ('shell', 'pm', 'list', 'instrumentation'):
                            if scenario == 'test suffix alone': return ''
                            return ('instrumentation:com.soundq.android.dev.test/androidx.test.runner.AndroidJUnitRunner '
                                    '(target=com.soundq.android.dev)\n'
                                    'instrumentation:com.soundq.designsystem.test/androidx.test.runner.AndroidJUnitRunner '
                                    '(target=com.soundq.designsystem.test)')
                        if args[:-1] == ('shell', 'cmd', 'package', 'query-activities', '--components', '--user', '0',
                                        '-a', 'android.intent.action.MAIN', '-c', 'android.intent.category.LAUNCHER', '-p'):
                            if scenario == 'unknown launcher state': return ''
                            if scenario == 'instrumentation with launcher': return args[-1] + '/.MainActivity'
                            return 'No activities found'
                        if args[:2] == ('pull', '/fixture/base.apk'):
                            Path(args[2]).write_bytes(device_bytes[0])
                            return ''
                        if args[0] == 'install':
                            if scenario in ('fresh API 26', 'fresh API 27'):
                                self.assertEqual(('--user', '0'), args[1:-1])
                            else:
                                self.assertEqual(('-R' if cert is None else '-r', '--user', '0'), args[1:-1])
                            installs.append(Path(args[-1]).read_bytes())
                            if scenario != 'readback mismatch': device_bytes[0] = installs[-1]
                            return 'Success'
                        self.fail(f'unexpected device operation {args}')
                    xml = ElementTree.Element('manifest', {release['ANDROID'] + 'versionCode': str(code)})
                    previous = 'old' if scenario in ('rotation', 'fresh with legacy trust', 'introduce preview trust',
                                                       'retired signer on a later version', 'same bytes',
                                                       'package changed', 'readback mismatch') else None
                    with patch('builtins.print'), patch.dict(os.environ, env, clear=True), patch.dict(install.__globals__,
                            device=device, certificate=lambda _: cert, manifest=lambda _: xml,
                            verify=lambda _: (1000000, 'stable', previous)):
                        if expected:
                            with self.assertRaisesRegex(SystemExit, expected):
                                install(new, '0' * 64 if scenario == 'wrong digest' else digest)
                        else:
                            install(new, digest)
                            self.assertIn('APK SHA256: ' + digest, (root / 'receipts/evidence.md').read_text())
                            self.assertEqual(new.read_bytes(), device_bytes[0])
                    if scenario in ('fresh', 'fresh API 26', 'fresh API 27', 'fresh API 28', 'fresh API 32',
                                    'only instrumentation', 'upgrade', 'rotation', 'readback mismatch'):
                        self.assertEqual([new.read_bytes()], installs)
                    else:
                        self.assertFalse(installs)
                        self.assertEqual(before, device_bytes[0])
                    if scenario == 'wrong digest': self.assertFalse(calls)

    def test_release_does_not_inherit_unrequested_preview_trust(self):
        import subprocess
        history = runpy.run_path(str(ROOT / 'android/scripts/release.py'))['preview_signer']
        with patch.dict(os.environ, {'ANDROID_HOME': 'test-sdk'}, clear=True):
            with patch.dict(history.__globals__, output=lambda *_: 'signing history'), self.assertRaises(SystemExit):
                history('apk', 'new')
            for error in ('The provided APK does not contain a valid lineage.', 'unrelated tool failure'):
                def failed(*args):
                    raise subprocess.CalledProcessError(1, args, stderr=error + '\n')
                with patch.dict(history.__globals__, output=failed):
                    if error.startswith('The provided APK'):
                        self.assertIsNone(history('apk', 'new'))
                    else:
                        with self.assertRaises(subprocess.CalledProcessError): history('apk', 'new')

    def test_verified_signer_formats_and_pinned_lineage(self):
        release = runpy.run_path(str(ROOT / 'android/scripts/release.py'))
        cert, previous = release['certificate'], release['preview_signer']
        old, new = 'a' * 64, 'b' * 64
        env = dict(ANDROID_HOME='test-sdk', OMP_RELEASE_CERT_SHA256=new, OMP_RELEASE_LINEAGE='approved')
        lineage = (f'Signer #1 in lineage certificate SHA-256 digest: {old}\n'
                   'Has installed data capability: true\nHas shared UID capability    : false\n'
                   'Has permission capability    : true\nHas rollback capability      : false\n'
                   'Has auth capability          : false\n'
                   f'Signer #2 in lineage certificate SHA-256 digest: {new}\n')
        with patch.dict(os.environ, env, clear=True):
            for heading in ('Signer #1', 'V2 Signer:', 'V3.0 Signer:'):
                report = ('Number of signers: 1\nVerified using v3 scheme (APK Signature Scheme v3): true\n'
                          f'{heading} certificate SHA-256 digest: {new}\n')
                with patch.dict(cert.__globals__, output=lambda *_: report):
                    self.assertEqual(new, cert('apk', release=True))
                for bad in (report.replace(new, old), report.replace(new, new + '0'),
                            report.replace('true', 'false'), report + 'Signer #1 certificate DN: CN=Android Debug\n'):
                    with patch.dict(cert.__globals__, output=lambda *_: bad), self.assertRaises(SystemExit):
                        cert('apk', release=True)
            for value in (lineage, lineage.replace('true', 'false'), lineage.replace('false', 'true'),
                          lineage.replace('permission capability    : true', 'permission capability    : false'),
                          lineage.replace('auth capability          : false', 'auth capability          : true'),
                          lineage.replace('shared UID capability    : false', 'shared UID capability    : true'),
                          lineage.replace(new, old)):
                with patch.dict(previous.__globals__, output=lambda *_: value):
                    if value == lineage:
                        self.assertEqual(old, previous('apk', new))
                    else:
                        with self.assertRaises(SystemExit): previous('apk', new)
            with patch.dict(previous.__globals__, output=lambda *args: lineage if args[3] == 'approved' else ''), \
                    self.assertRaisesRegex(SystemExit, 'approved signing history'):
                previous('apk', new)

    def test_runner_context_is_not_used_in_job_environment(self):
        import re
        for name in ("ci.yml", "native-clients.yml", "native-preview.yml", "android-package.yml", "nightly-apk.yml"):
            workflow = (ROOT / ".github/workflows" / name).read_text()
            for block in re.findall(r"(?m)^    env:\n((?:      .*\n|\n)*)", workflow):
                self.assertNotRegex(block, r"\$\{\{\s*runner\.", name)

    def test_delivery_ci_supplies_explicit_temporary_root(self):
        import re
        import subprocess
        import textwrap
        for name in ("ci.yml", "native-clients.yml", "android-package.yml", "nightly-apk.yml"):
            workflow = (ROOT / ".github/workflows" / name).read_text()
            setup = re.search(r"(?m)^      - name: Prepare (?:temporary root|private build directories)\n"
                              r"        run: \|\n((?:          .*\n)+)", workflow)
            self.assertIsNotNone(setup, name)
            assert setup is not None
            with tempfile.TemporaryDirectory(dir=os.environ["TMPDIR"]) as directory:
                root = Path(directory)
                runner = root / "runner"
                runner.mkdir()
                exported = root / "github-env"
                env = {"PATH": os.environ["PATH"], "RUNNER_TEMP": str(runner), "GITHUB_ENV": str(exported)}
                result = subprocess.run(["bash", "-eu", "-c", textwrap.dedent(setup[1])],
                                        env=env, capture_output=True, text=True)
                self.assertEqual(0, result.returncode, result.stderr)
                values = dict(line.split("=", 1) for line in exported.read_text().splitlines())
                self.assertEqual(str(runner if name == "ci.yml" else runner / "compose-tmp"), values["TMPDIR"])
                self.assertTrue(Path(values["TMPDIR"]).is_dir())
                if name != "ci.yml":
                    self.assertEqual(str(runner / "compose-gradle"), values["GRADLE_USER_HOME"])
                    self.assertTrue(Path(values["GRADLE_USER_HOME"]).is_dir())

    def test_vendored_source_pins_and_distributed_notices(self):
        pins = {
            "client/native/file_decoder/third_party/dr_mp3.h": "390e4e0ef0cff80fb86ebf1b461d6947cfa4ed699a4fe107e5a5e69a47db2950",
            "client/native/third_party/signalsmith/stretch.tar.gz": "4dc468e46f208415ca66567cacfd8fb22b01d321fcdb4c2452278fee2426b09d",
            "client/native/third_party/signalsmith/linear.tar.gz": "e6d6a914189894fd728111b2a3209445ecd065aa9a5c1958f41b64ac3cef8b32",
        }
        for name, digest in pins.items():
            self.assertEqual(digest, hashlib.sha256((ROOT / name).read_bytes()).hexdigest(), name)
        notices = ROOT / "android/app/src/main/assets/licenses"
        self.assertIn((notices / "dr_mp3-NOTICE.txt").read_bytes(),
                      (ROOT / "client/native/file_decoder/third_party/dr_mp3.h").read_bytes())
        self.assertEqual("cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30",
                         hashlib.sha256((notices / "oboe-LICENSE.txt").read_bytes()).hexdigest())
        for name in ("Signalsmith-Stretch-LICENSE.txt", "Signalsmith-Linear-LICENSE.txt"):
            self.assertEqual((ROOT / "client/native/third_party/signalsmith" / name).read_bytes(),
                             (ROOT / "android/app/src/main/assets/licenses" / name).read_bytes())


if __name__ == "__main__":
    unittest.main()
