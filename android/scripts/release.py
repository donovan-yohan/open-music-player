"""Private Android release boundary. Invoke with scripts/dogfood-android."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit
from xml.etree import ElementTree

ROOT = Path(__file__).resolve().parents[2]
PACKAGE = 'com.soundq.android.dev'
ANDROID = '{http://schemas.android.com/apk/res/android}'


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def setting(key):
    value = os.environ.get(key)
    require(value, 'Set ' + key + ' explicitly.')
    return value


def sha(apk):
    return hashlib.sha256(apk.read_bytes()).hexdigest()


def output(*args):
    return subprocess.check_output(args, cwd=ROOT, text=True, stdin=subprocess.DEVNULL,
                                   stderr=subprocess.PIPE, timeout=90).strip()


def tool(name):
    return Path(setting('ANDROID_HOME')) / 'build-tools/37.0.0' / name


def private_inputs():
    api = setting('OMP_API_BASE_URL')
    message = 'OMP_API_BASE_URL must be the approved real HTTPS /api/v1 endpoint.'
    require(re.fullmatch(r'https://[^/\s\\?#@%"\x00-\x1f\x7f]+/api/v1', api), message)
    try:
        url = urlsplit(api)
        host = (url.hostname or '').rstrip('.')
        require(host and host != 'invalid' and not host.endswith('.invalid') and url.port != 0, message)
    except ValueError:
        raise SystemExit(message)
    require(re.fullmatch('[0-9a-f]{40}', setting('OMP_SOURCE_REF')), 'Use the full source commit.')
    require(re.fullmatch(r'[A-Za-z0-9._-]+', setting('OMP_BUILD_ID')), 'Invalid OMP_BUILD_ID.')
    require(re.fullmatch('[0-9a-f]{64}', setting('OMP_RELEASE_CERT_SHA256')), 'Pin the release certificate SHA-256.')
    apk = Path(setting('OMP_RELEASE_APK'))
    require(apk.is_absolute() and ROOT not in apk.resolve().parents, 'Select a private APK path outside the checkout.')
    return apk


def manifest(apk):
    analyzer = Path(setting('ANDROID_HOME')) / 'cmdline-tools/latest/bin/apkanalyzer'
    xml = ElementTree.fromstring(output(analyzer, 'manifest', 'print', apk))
    require(xml.get('package') == PACKAGE, 'Unexpected application ID.')
    return xml


def check_product(apk):
    xml = manifest(apk)
    app = xml.find('application')
    require(app is not None and app.get(ANDROID + 'name') == 'com.soundq.android.SoundQApplication'
            and app.get(ANDROID + 'label') == 'SoundQ' and xml.find('instrumentation') is None
            and all(app.get(ANDROID + key, 'false') == 'false' for key in ('debuggable', 'testOnly', 'usesCleartextTraffic')),
            'Not the normal non-debuggable SoundQ application.')
    version = (ROOT / 'android/version.txt').read_text().strip()
    require(xml.get(ANDROID + 'versionName') == version, 'Wrong release version.')
    code = int(xml.attrib[ANDROID + 'versionCode'])
    major, minor, patch = map(int, version.split('.'))
    require(code == major * 1_000_000 + minor * 1000 + patch, 'Wrong Android version code.')
    analyzer = Path(setting('ANDROID_HOME')) / 'cmdline-tools/latest/bin/apkanalyzer'
    dex = output(analyzer, 'dex', 'code', '--class', 'com.soundq.android.BuildConfig', apk)
    fields = dict(re.findall(r'^\.field public static final (\w+):\S+ = (.+)$', dex, re.MULTILINE))
    expected = {'APPLICATION_ID': PACKAGE, 'BUILD_TYPE': 'release', 'VERSION_NAME': version,
                **{key: setting(key) for key in ('OMP_API_BASE_URL', 'OMP_SOURCE_REF', 'OMP_BUILD_ID')}}
    for key, value in expected.items():
        require(fields.get(key) == json.dumps(value), 'Wrong packaged ' + key + '.')
    require(fields.get('DEBUG') == 'false' and int(fields['VERSION_CODE'], 0) == code, 'Wrong packaged build type or code.')
    return version, code


def certificate(apk, release=False):
    report = output(tool('apksigner'), 'verify', '--verbose', '--print-certs', apk)
    certs = re.findall(r'^(?:Signer #\d+|V[1-4](?:\.\d+)? Signer:) certificate SHA-256 digest: ([0-9a-fA-F]{64})$',
                       report, re.MULTILINE)
    require(len(set(certs)) == 1 and 'Number of signers: 1' in report.splitlines(), 'Expected one verified signer.')
    if release:
        require('Verified using v3 scheme (APK Signature Scheme v3): true' in report.splitlines()
                and 'CN=Android Debug' not in report and certs[0].lower() == setting('OMP_RELEASE_CERT_SHA256'),
                'Expected the pinned release signer and a v3 signature.')
    return certs[0].lower()


def preview_signer(apk, signer):
    def proof(path):
        return output(tool('apksigner'), 'lineage', '--in', path, '--print-certs')

    lineage = os.environ.get('OMP_RELEASE_LINEAGE')
    try:
        actual = proof(apk)
    except subprocess.CalledProcessError as error:
        # Build Tools 37 reports absence separately from verification failure.
        if not lineage and error.returncode == 1 and (error.stderr or '').strip() == (
                'The provided APK does not contain a valid lineage.'):
            return None
        raise
    require(lineage, 'APK carries an unrequested signing history.')
    require(actual == proof(lineage), 'APK does not carry the approved signing history.')
    certs = re.findall(r'^Signer #\d+ in lineage certificate SHA-256 digest: ([a-f0-9]{64})$', actual, re.MULTILINE)
    first = actual.partition('Signer #2 in lineage')[0]
    # AndroidX declares a package-scoped signature permission. Android checks
    # both its ownership and the installed data when the preview key rotates.
    capabilities = re.findall(r'^Has (.+?) capability *: (true|false)$', first, re.MULTILINE)
    expected = {'installed data': 'true', 'permission': 'true', 'shared UID': 'false',
                'rollback': 'false', 'auth': 'false'}
    require(len(certs) == 2 and certs[0] != signer and certs[1] == signer
            and len(capabilities) == len(expected) and dict(capabilities) == expected,
            'Expected only installed-data and signature-permission continuity.')
    return certs[0]


def verify(apk):
    signer = certificate(apk, release=True)
    previous = preview_signer(apk, signer)
    version, code = check_product(apk)
    print(f'SoundQ {version} ({code}) · APK SHA256: {sha(apk)}')
    return code, signer, previous


def build(apk):
    def check_source():
        require(output('git', 'rev-parse', 'HEAD') == setting('OMP_SOURCE_REF')
                and not output('git', 'status', '--porcelain', '--untracked-files=all'),
                'Build a clean checkout of the selected commit.')
    check_source()
    require(not apk.exists(), 'Choose a new APK path; do not overwrite a release.')
    store = Path(setting('OMP_RELEASE_KEYSTORE'))
    require(store.is_absolute() and store.is_file() and ROOT not in store.resolve().parents,
            'Use an existing private release keystore outside this checkout.')
    alias = setting('OMP_RELEASE_KEY_ALIAS')
    lineage = os.environ.get('OMP_RELEASE_LINEAGE')
    flags = ['-POMP_ROTATED_SIGNER=true'] if lineage else []
    subprocess.run([sys.executable, ROOT / 'scripts/android-product', 'release', *flags],
                   cwd=ROOT, stdin=subprocess.DEVNULL, check=True)
    check_source()
    unsigned = ROOT / 'android/app/build/outputs/apk/release/app-release-unsigned.apk'
    apk.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=apk.parent) as temp:
        source, signed = Path(temp) / 'unsigned.apk', Path(temp) / 'signed.apk'
        shutil.copyfile(unsigned, source)
        check_product(source)
        rotation = ['--lineage', lineage, '--rotation-min-sdk-version', '28',
                    '--v1-signing-enabled', 'false', '--v2-signing-enabled', 'false'] if lineage else []
        # Only the SDK signer consumes the password, via stdin. Never pass it to Gradle.
        subprocess.run([tool('apksigner'), 'sign', '--debuggable-apk-permitted', 'false',
                        '--v3-signing-enabled', 'true', '--v4-signing-enabled', 'false', *rotation,
                        '--ks', store, '--ks-key-alias', alias, '--ks-pass', 'stdin', '--out', signed, source], check=True)
        verify(signed)
        os.link(signed, apk)  # Atomic, no replacement of another build.


def device(*args, check=True):
    proc = subprocess.run(['adb', '-s', setting('ANDROID_SERIAL'), *args], capture_output=True,
                          text=True, stdin=subprocess.DEVNULL, timeout=120, check=check)
    return proc.stdout.strip()


def check_fresh_inventory(user):
    packages = device('shell', 'pm', 'list', 'packages', '-u', '--user', user).splitlines()
    require(packages and all(re.fullmatch(r'package:[\w.]+', row) for row in packages),
            'Cannot confirm package inventory.')
    related = [row.removeprefix('package:') for row in packages
               if row.startswith(('package:com.soundq.', 'package:com.openmusicplayer.'))]
    if not related:
        return
    # A test APK can outlive its target. A suffix alone is not evidence: the
    # package manager must recognize instrumentation and find no launcher.
    runners = device('shell', 'pm', 'list', 'instrumentation')
    tests = re.findall(r'^instrumentation:([\w.]+\.test)/\S+ \(target=[\w.]+\)$', runners, re.MULTILINE)
    for name in related:
        require(name in tests and device('shell', 'cmd', 'package', 'query-activities', '--components',
                                         '--user', user, '-a', 'android.intent.action.MAIN',
                                         '-c', 'android.intent.category.LAUNCHER', '-p', name) == 'No activities found',
                'A related app already exists; do not install a second one.')


def confirms_absence(metadata, sdk):
    missing = 'Unable to find package: ' + PACKAGE
    if metadata == missing:
        return True
    # Before Android 13, dumpsys includes the global change log and reports
    # absence in two sections. Never accept a missing line alongside app data.
    lines = [line.strip() for line in metadata.splitlines() if line.strip()]
    return (sdk < 33 and len(lines) >= 6 and lines[0] == 'Package Changes:'
            and re.fullmatch(r'Sequence number=\d+', lines[1])
            and all(re.fullmatch(r'User \d+:|No packages changed|seq=\d+, package=[\w.]+', row)
                    for row in lines[2:-4])
            and lines[-4:] == ['Dexopt state:', missing, 'Compiler stats:', missing])


def install_target(user):
    rows = [line.split() for line in device('devices', '-l').splitlines()]
    states = [row[1] for row in rows if len(row) > 1 and row[0] == setting('ANDROID_SERIAL')]
    require(states == ['device'] and device('get-state') == 'device'
            and device('shell', 'am', 'get-current-user') == user,
            'Target or current user changed.')
    policy = device('shell', 'dumpsys', 'window', 'policy')
    require(re.findall(r'^\s*showing=(\w+)\s*$', policy, re.MULTILINE) == ['false'], 'Unlock the requested device.')
    level = device('shell', 'getprop', 'ro.build.version.sdk')
    require(re.fullmatch(r'[1-9][0-9]{1,2}', level) and int(level) >= 26, 'Unsupported or unknown Android API level.')
    sdk = int(level)
    path = device('shell', 'pm', 'path', '--user', user, PACKAGE, check=False)
    metadata = device('shell', 'dumpsys', 'package', PACKAGE)
    if not path:
        require(confirms_absence(metadata, sdk), 'Existing package is not readable; preserving it.')
        require(os.environ.get('OMP_ALLOW_ANDROID_FRESH') == '1', 'Authorize a first install separately.')
        check_fresh_inventory(user)
        return None, sdk
    # A package update replaces the binary for every installed Android profile.
    users = re.findall(r'^\s*User (\d+):[^\n]*\binstalled=true\b', metadata, re.MULTILINE)
    require(users == [user], 'Cannot rule out an update to other profiles.')
    require(re.fullmatch(r'package:/[^\s]+/base\.apk', path), 'Unexpected installed package layout.')
    return path.removeprefix('package:'), sdk


def install(apk, expected):
    require(setting('OMP_ALLOW_ANDROID_INSTALL') == '1', 'Installation not authorized.')
    user = setting('OMP_ANDROID_USER')
    require(user.isdecimal(), 'Specify the intended Android user number.')
    evidence = Path(setting('OMP_DOGFOOD_EVIDENCE_DIR'))
    require(evidence.is_absolute() and ROOT not in evidence.resolve().parents, 'Use a private evidence directory.')
    with tempfile.TemporaryDirectory(dir=setting('TMPDIR')) as temp:
        candidate = Path(temp) / 'candidate.apk'
        shutil.copyfile(apk, candidate)
        require(sha(candidate) == expected, 'APK SHA256 mismatch.')
        code, signer, previous = verify(candidate)
        path, sdk = install_target(user)
        status = 'Fresh install'
        require(path or previous is None, 'A first install needs a release without a signing history.')
        if path:
            before = Path(temp) / 'before.apk'
            device('pull', path, str(before))
            old_signer = certificate(before)
            old_code = int(manifest(before).attrib[ANDROID + 'versionCode'])
            require(old_signer == signer or (old_signer == previous and old_code == 1),
                    'Signer mismatch. Preserve the installed app and data.')
            if sha(before) == expected:
                status = 'Already installed'
            else:
                require(previous is None or old_signer == previous,
                        'Only a preview upgrade may introduce signing history.')
                require(code > old_code, 'Bump android/version.txt: refusing downgrade or reuse of a version code.')
                status = 'Updated in place'
        evidence.mkdir(mode=0o700, parents=True, exist_ok=True)
        require(evidence.is_dir() and not evidence.stat().st_mode & 0o077, 'Use a private evidence directory (0700).')
        if status != 'Already installed':
            require(install_target(user) == (path, sdk), 'Package changed during admission.')
            # API 26–27 reject -R and default to no replacement. API 28+
            # defaults to replacement, so explicitly forbid it on first install.
            flags = ['-r'] if path else (['-R'] if sdk >= 28 else [])
            try:
                result = device('install', *flags, '--user', user, str(candidate))
            except subprocess.CalledProcessError as error:
                # Keep the platform reason but not paths, device IDs or other device output.
                reason = re.search(r'\bINSTALL_(?:PARSE_)?FAILED_[A-Z_]+\b', (error.stderr or '') + (error.stdout or ''))
                if reason:
                    raise SystemExit(reason.group() + ': inspect the installed state before retrying.')
                raise
            require('Success' in result.splitlines(), 'Installation not confirmed. Inspect before retrying.')
        received, received_sdk = install_target(user)
        require(received and received_sdk == sdk, 'Installed APK is missing or the device changed.')
        after = Path(temp) / 'after.apk'
        device('pull', received, str(after))
        require(sha(after) == expected, 'Installed bytes differ from the approved APK.')
        receipt = f'{status}: {PACKAGE} ({code})\nAPK SHA256: {expected}\nExact installed bytes verified.\n'
        with tempfile.NamedTemporaryFile(mode='w', dir=evidence, delete=False) as result:
            result.write(receipt)
        os.replace(result.name, evidence / 'evidence.md')
        print(receipt, end='')


def main(action):
    os.umask(0o077)
    if action == 'check-unsigned':
        check_product(ROOT / 'android/app/build/outputs/apk/release/app-release-unsigned.apk')
        return
    require(action in ('build', 'verify', 'install'), 'Unsupported release action.')
    apk = private_inputs()
    if action == 'build':
        build(apk)
    elif action == 'verify':
        verify(apk)
    else:
        install(apk, setting('OMP_RELEASE_SHA256'))


if __name__ == '__main__':
    try:
        main(sys.argv[1])
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, ElementTree.ParseError) as error:
        raise SystemExit(f'Release operation failed ({type(error).__name__}). Inspect device state before retrying.')
