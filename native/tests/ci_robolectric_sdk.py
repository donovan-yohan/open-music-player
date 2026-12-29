"""Stage the exact Robolectric SDKs used by the Native Android host-test job."""
import hashlib
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time


# Central can redirect hosted runners. Use one fixed mirror, never follow a redirect.
CENTRAL = 'https://maven-central.storage-download.googleapis.com/maven2/org/robolectric/android-all-instrumented'
# Both classes run on API 34; API 35 is the JDK 17 compile-resource pin.
# Sizes and SHA-512 pins are of the original Maven Central JARs, not a cache manifest.
API34 = '14-robolectric-10818077-i7'
SDK_PINS = {
    API34: (151142227, '7cdc0b1306e7865f1acd25a363073149654caee5b8e278c5ae37ff4724185724eff39f0b0111800b521e640bb28698d9d2e655134a801569a0f07470e7b5f455'),
    '15-robolectric-13954326-i7': (200643142, '5fc64ffccf4788154162686b3966ddd63abea8326542c465e2a7f0129fc92770d0e1e8ddcfabd7f1500e491ec02e3b4104b9e51b61fccd9cf08006c9dc02987c'),
}


def jar_name(version):
    return f'android-all-instrumented-{version}.jar'


def cache_hit(prefix, root):
    key, lookup, restored = (os.environ.get(prefix + suffix) for suffix in ('_KEY', '_LOOKUP', '_RESTORED'))
    if not key or (lookup, restored) not in (('', ''), ('true', 'true')):
        raise SystemExit('Robolectric SDK staging: incomplete exact cache lookup/restore')
    if lookup == 'true':
        if not root.is_dir() or root.resolve(strict=True) != root or root.stat().st_uid != os.getuid():
            raise SystemExit('Robolectric SDK staging: restored root missing or not an owned directory')
        return True
    if os.path.lexists(root):
        raise SystemExit('Robolectric SDK staging: unexpected cache tree on miss')
    return False


def regular_jar(jar, size):
    info = jar.lstat()
    if (jar.resolve(strict=True) != jar or not stat.S_ISREG(info.st_mode) or info.st_nlink != 1
            or info.st_uid != os.getuid() or info.st_size != size):
        raise SystemExit(f'Robolectric SDK staging: {jar.name}: invalid file type, owner or size')


def verify_jar(jar, version):
    size, digest = SDK_PINS[version]
    regular_jar(jar, size)
    with jar.open('rb') as stream:
        if hashlib.file_digest(stream, 'sha512').hexdigest() != digest:
            raise SystemExit(f'Robolectric SDK staging: {version}: SHA-512 mismatch')
    jar.chmod(0o400)


def verify(directory, check):
    if {p.name for p in directory.iterdir()} != {jar_name(v) for v in SDK_PINS}:
        raise SystemExit('Robolectric SDK staging: incomplete or unexpected native cache inventory')
    for version in SDK_PINS:
        check()
        verify_jar(directory / jar_name(version), version)


def download(version, jar, size, check):
    check()
    try:
        child = subprocess.Popen([
            'curl', '--disable', '--silent', '--fail', '--proto', '=https',
            '--connect-timeout', '8', '--max-time', '30', '--retry', '0',
            '--max-filesize', str(size), '--output', str(jar), '--write-out', '%{http_code}',
            f'{CENTRAL}/{version}/{jar.name}',
        ], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    except OSError:
        raise SystemExit(f'Robolectric SDK staging: {version}: cannot launch downloader') from None
    # The handler only latches. Even a signal inside Popen returns here with
    # the direct curl child owned; kill on failure and reap before unwinding.
    with child:
        try:
            deadline = time.monotonic() + 75
            while True:
                check()
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise SystemExit(f'Robolectric SDK staging: {version}: transfer deadline')
                try:
                    output, _ = child.communicate(timeout=min(0.2, remaining))
                    break
                except subprocess.TimeoutExpired:
                    continue
        except BaseException:
            child.kill()
            raise
    check()
    if child.returncode or output != b'200':
        status = output.decode('ascii') if re.fullmatch(rb'[0-9]{3}', output) else 'unknown'
        raise SystemExit(f'Robolectric SDK staging: {version}: HTTP {status}, curl exit {child.returncode}')


def stage_sdk(output, check=lambda: None):
    check()
    root = Path(os.environ['RUNNER_TEMP'])
    if (os.environ.get('RUNNER_ENVIRONMENT') != 'github-hosted' or not root.is_absolute()
            or any(c in str(root) for c in '\r\n') or output.parent != root
            or not output.is_dir() or output.resolve(strict=True) != output):
        raise SystemExit('Robolectric SDK staging: expected a fresh hosted job directory')
    ready = root / 'native-robolectric-cache'
    restored = cache_hit('NATIVE_CACHE', ready)
    if restored:
        ready.chmod(0o700)
        verify(ready, check)
        source = 'native cache'
    else:
        compose = root / 'compose-robolectric-cache'
        bootstrap = cache_hit('COMPOSE_CACHE', compose)
        with tempfile.TemporaryDirectory(prefix='sdk-staging-', dir=output) as staging:
            pending = Path(staging) / 'sdk'
            pending.mkdir(mode=0o700)
            for version, (size, _) in SDK_PINS.items():
                check()
                jar = pending / jar_name(version)
                if bootstrap and version == API34:
                    # Consume only this shared leaf, never the donor directory as an SDK.
                    donor = compose / 'verified' / 'sdk' / jar.name
                    regular_jar(donor, size)
                    shutil.copyfile(donor, jar)
                else:
                    download(version, jar, size, check)
                check()
                verify_jar(jar, version)
            # The private root moves only after the entire native inventory has passed.
            check()
            pending.rename(ready)
        source = 'Compose API 34 + Google Cloud Maven Central mirror API 35' if bootstrap else 'Google Cloud Maven Central mirror'
    try:
        with open(os.environ['GITHUB_OUTPUT'], 'a') as stream:
            check()
            stream.write(f'stage={ready}\n')
    except BaseException:
        if not restored:
            shutil.rmtree(ready)  # Verified on this miss, but never handed off.
        raise
    # Both forks (and any detached descendants) keep the admitted tree until hosted job teardown.
    print(f'Robolectric SDK staging: verified API 34 runtime and API 35 compile resources from {source}', flush=True)
    return ready


def report_presentation_failure(phase, output, test_class):
    """Print a bounded, allowlisted setup classification, never log/XML bytes."""
    signals = {
        b'SSLHandshakeException': 'tls-handshake',
        b'UnknownHostException': 'dns-resolution',
        b'SocketTimeoutException': 'socket-timeout',
        b'Server returned HTTP response code:': 'http-refusal',
        b'SHA-512 mismatch': 'checksum-mismatch',
        b'Failed to fetch maven artifact org.robolectric:android-all-instrumented:': 'sdk-maven-fetch',
        b'Path is not a file:': 'sdk-file-missing',
        b'Unable to read file:': 'sdk-file-unreadable',
        b'Could not resolve all files for configuration': 'gradle-dependency-resolution',
    }
    found = set()
    xml_name = f'project/app/build/test-results/testDebugUnitTest/TEST-com.soundq.nativepreview.{test_class}.xml'
    reports = 0
    try:
        for work in (output, *sorted(output.iterdir())[:9]):
            xml = work / xml_name
            with_log = work / 'gradle.log'
            for path in (xml, with_log):
                if not path.is_file():
                    continue
                reports += path == xml
                with path.open('rb') as stream:
                    text = stream.read(128 * 1024)
                found.update(label for token, label in signals.items() if token in text)
    except OSError:
        found.add('diagnostic-read-unavailable')
    print(f'Native Android presentation failure ({phase}): {reports} JUnit report(s); '
          + (', '.join(sorted(found)) if found else 'no classified setup cause'), file=sys.stderr)


def main():
    cancelled = 0

    def interrupt(signum, _frame):
        nonlocal cancelled
        cancelled = cancelled or signum

    def check():
        if cancelled:
            raise SystemExit(128 + cancelled)

    for signum in (signal.SIGINT, signal.SIGTERM):
        signal.signal(signum, interrupt)
    stage_sdk(Path(os.environ['NATIVE_CURSOR_ROOT']), check)


if __name__ == '__main__':
    main()
