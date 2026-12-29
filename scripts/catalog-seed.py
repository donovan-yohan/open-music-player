#!/usr/bin/env python3
"""Fetch or check a dated MusicBrainz core archive or mirror set. No database access."""
from __future__ import annotations

import argparse
import contextlib
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tarfile
import tempfile

BASE = "https://data.metabrainz.org/pub/musicbrainz/data/fullexport/"
# MusicBrainz Database / Download, section “ASC files”. Only public verification.
SIGNER = "D5E63B4BDCCE195642948684B8FC2375C777580F"
CORE = "mbdump.tar.bz2"
REPLICA = (CORE, "mbdump-derived.tar.bz2", "mbdump-cover-art-archive.tar.bz2",
           "mbdump-event-art-archive.tar.bz2", "mbdump-stats.tar.bz2")
LIMIT = 32 * 1024**3


def require(condition, message):
    if not condition:
        raise ValueError(message)


def check_release(value):
    require(re.fullmatch(r"[0-9]{8}-[0-9]{6}", value), "invalid snapshot name")
    datetime.datetime.strptime(value, "%Y%m%d-%H%M%S")
    return value


def export_timestamp(value):
    # PostgreSQL trims trailing fractional zeros and may use a short UTC offset.
    # Older Python fromisoformat versions only accept three or six digits.
    stamp = re.sub(r"[+]00$", "+00:00", value).replace("T", " ")
    pattern = "%Y-%m-%d %H:%M:%S" + (".%f" if "." in stamp else "") + "%z"
    try:
        return datetime.datetime.strptime(stamp, pattern)
    except ValueError as error:
        raise ValueError("invalid signed timestamp") from error


def directory(path):
    require(path.is_absolute() and path.is_dir() and path.resolve(strict=True) == path,
            "use an existing absolute directory without symlinks")
    return path


def regular(path, limit, *, minimum=1):
    mode = path.lstat()
    require(stat.S_ISREG(mode.st_mode) and mode.st_nlink == 1 and minimum <= mode.st_size <= limit,
            "expected a single regular file within the size limit")
    return mode


def verify_manifest(folder, keyring, names):
    regular(keyring, 1 << 20)
    signature = folder / "SHA256SUMS.asc"
    manifest = folder / "SHA256SUMS"
    regular(signature, 65536)
    regular(manifest, 65536)
    data = manifest.read_bytes()
    with tempfile.TemporaryDirectory(prefix="catalog-verify-") as gpg_home:
        result = subprocess.run([
            "gpgv", "--homedir", gpg_home, "--keyring", str(keyring.resolve(strict=True)),
            "--status-fd", "1", str(signature), "-",
        ], input=data, capture_output=True, timeout=30)
    signers = re.findall(rb"^\[GNUPG:\] VALIDSIG ([0-9A-F]+) ", result.stdout, re.MULTILINE)
    require(result.returncode == 0 and signers == [SIGNER.encode()], "unverified MusicBrainz manifest")
    expected = {}
    for name in names:
        pattern = rb"^([a-f0-9]{64}) [ *]" + re.escape(name.encode("ascii")) + rb"$"
        digests = re.findall(pattern, data, re.MULTILINE)
        require(len(digests) == 1, "missing or ambiguous digest: " + name)
        expected[name] = digests[0].decode("ascii")
    return expected


def digest_of(stream):
    digest = hashlib.sha256()
    while data := stream.read(1024 * 1024):
        digest.update(data)
    return digest.hexdigest()


def verify_archive(path, expected):
    before = regular(path, LIMIT)
    with path.open("rb") as source:
        require(digest_of(source) == expected, "metadata digest mismatch: " + path.name)
        source.seek(0)
        # Read the signed archive's own bounded metadata, never extract paths.
        receipt = {}
        with tarfile.open(fileobj=source, mode="r|bz2") as archive:
            for member in archive:
                if member.name in {"COPYING", "README"} and member.size <= 65536:
                    continue
                if member.name not in {"SCHEMA_SEQUENCE", "REPLICATION_SEQUENCE", "TIMESTAMP"}:
                    break
                require(member.isfile() and member.name not in receipt and member.size <= 128,
                        "invalid metadata header")
                receipt[member.name] = archive.extractfile(member).read().decode("ascii").strip()
        require(receipt.get("SCHEMA_SEQUENCE") == "31", "unsupported MusicBrainz schema")
        sequence = int(receipt.get("REPLICATION_SEQUENCE", "0"))
        require(sequence > 0 and receipt.get("TIMESTAMP"), "missing replication watermark")
        after = path.lstat()
        require(os.path.samestat(before, after) and before.st_size == after.st_size and
                before.st_mtime_ns == after.st_mtime_ns, "archive changed during verification")
        return {"schema": 31, "sequence": sequence, "timestamp": receipt["TIMESTAMP"],
                "sha256": expected, "bytes": before.st_size}


def fetch(folder, release, name, limit, expected=None):
    target = folder / name
    if os.path.lexists(target):
        regular(target, limit)
        return target
    part = folder / (name + ".part")
    if os.path.lexists(part):
        regular(part, limit, minimum=0)
        # A completed transfer can be interrupted before the final rename.
        # A Range request starting at EOF can fail with HTTP 416.
        if expected is not None:
            with part.open("rb") as stream:
                if digest_of(stream) == expected:
                    return part
    # Never resume over a different date or manifest.
    opts = ["--continue-at", "-"] if name in REPLICA else []
    status = subprocess.run([
        "curl", "--disable", "--fail", "--silent", "--show-error", "--proto", "=https",
        "--connect-timeout", "20", "--max-time", "43200", "--speed-limit", "16384",
        "--speed-time", "120", "--max-filesize", str(limit), "--output", str(part),
        "--write-out", "%{response_code}", *opts, BASE + release + "/" + name,
    ], capture_output=True, timeout=43300)
    require(status.returncode == 0 and status.stdout in (b"200", b"206"),
            "transfer incomplete; keep this dated directory and retry")
    regular(part, limit)
    if name not in REPLICA:
        part.rename(target)
        return target
    return part


def check_cache(root, local, nfs):
    directory(root)
    require(bool(local) != bool(nfs), "choose --local or supply the expected --nfs-source")
    if nfs:
        result = subprocess.run(["findmnt", "--json", "--mountpoint", str(root),
                                 "--output", "TARGET,SOURCE,FSTYPE,OPTIONS"],
                                capture_output=True, check=True, timeout=10)
        mounts = json.loads(result.stdout)["filesystems"]
        require(len(mounts) == 1 and mounts[0]["source"] == nfs and
                mounts[0]["target"] == str(root) and mounts[0]["fstype"] in ("nfs", "nfs4") and
                "rw" in mounts[0]["options"].split(","), "expected writable NFS export not mounted")
    marker = root / ".soundq-catalog"
    regular(marker, 128)
    require(marker.read_bytes() == b"soundq-catalog-v1\n", "missing catalog volume marker")


@contextlib.contextmanager
def lock_directory(folder, writing):
    # NFS requires write access to a regular file for exclusive locks. Offline
    # verification can also inspect an immutable, manually provisioned archive.
    fd = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    lock = None
    try:
        mode = (os.O_RDWR | os.O_CREAT) if writing else os.O_RDONLY
        try:
            lock = os.open(".catalog.lock", mode | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600, dir_fd=fd)
        except FileNotFoundError:
            if writing:
                raise
        if lock is not None:
            info = os.fstat(lock)
            require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "invalid catalog lock")
            fcntl.flock(lock, (fcntl.LOCK_EX if writing else fcntl.LOCK_SH) | fcntl.LOCK_NB)
        require(os.path.samestat(os.fstat(fd), folder.lstat()), "snapshot directory changed")
        yield fd
    finally:
        if lock is not None:
            os.close(lock)
        os.close(fd)


def run(args):
    release = check_release(args.snapshot)
    started = datetime.datetime.strptime(release, "%Y%m%d-%H%M%S").replace(tzinfo=datetime.timezone.utc)
    root = directory(args.root)
    folder = root / release
    if args.fetch:
        check_cache(root, args.local, args.nfs_source)
        folder.mkdir(mode=0o700, exist_ok=True)
    directory(folder)
    with lock_directory(folder, args.fetch) as locked:
        if args.fetch:
            for name in ("SHA256SUMS", "SHA256SUMS.asc"):
                fetch(folder, release, name, 65536)
        names = REPLICA if args.replica else (CORE,)
        expected = verify_manifest(folder, args.keyring, names)
        verified = {}
        for name in names:
            if args.fetch:
                check_cache(root, args.local, args.nfs_source)
                require(os.path.samestat(os.fstat(locked), folder.lstat()), "snapshot directory changed")
            path = fetch(folder, release, name, LIMIT, expected[name]) if args.fetch else folder / name
            receipt = verify_archive(path, expected[name])
            stamp = export_timestamp(receipt["timestamp"])
            # RunExport names the folder before MBDump gets SELECT NOW().
            # Accept the named UTC second or its immediate successor only.
            require(stamp.utcoffset() == datetime.timedelta(0) and
                    datetime.timedelta(0) <= stamp - started < datetime.timedelta(seconds=2),
                    "signed timestamp does not match snapshot name")
            if name != CORE:
                require(all(verified[CORE][k] == receipt[k] for k in ("schema", "timestamp", "sequence")),
                        "replica archives disagree on watermark")
            if path != folder / name:
                check_cache(root, args.local, args.nfs_source)
                require(os.path.samestat(os.fstat(locked), folder.lstat()), "snapshot directory changed")
                require(not os.path.lexists(folder / name), "snapshot already published")
                path.rename(folder / name)
            verified[name] = receipt
    return {"snapshot": release, **verified[CORE], "archives": verified}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", required=True, type=Path, help="absolute cache directory")
    parser.add_argument("--snapshot", required=True, help="dated UTC directory, YYYYMMDD-HHMMSS")
    parser.add_argument("--keyring", required=True, type=Path, help="dedicated public MusicBrainz .gpg keyring")
    parser.add_argument("--fetch", action="store_true", help="explicitly download missing files; default is offline verification")
    parser.add_argument("--replica", action="store_true", help="require all five archives for an mbslave mirror")
    storage = parser.add_mutually_exclusive_group()
    storage.add_argument("--local", action="store_true", help="fetch to a local disk rather than NFS")
    storage.add_argument("--nfs-source", help="exact NFS source mounted on --root")
    args = parser.parse_args()
    os.umask(0o077)
    try:
        print(json.dumps(run(args), sort_keys=True))
    except (OSError, ValueError, KeyError, tarfile.TarError, subprocess.SubprocessError) as exc:
        print("catalog-seed:", str(exc) if isinstance(exc, ValueError) else type(exc).__name__, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
