#!/usr/bin/env python3
"""Offline controls for the signed MusicBrainz seed handoff."""
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import tarfile
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("catalog_seed", Path(__file__).with_name("catalog-seed.py"))
seed = importlib.util.module_from_spec(spec)
spec.loader.exec_module(seed)


def archive(schema="31", sequence=217, timestamp="2026-02-17 02:03:04.123456+00"):
    values = [("TIMESTAMP", (timestamp + "\n").encode()), ("COPYING", b"License"),
              ("README", b"Notes"), ("REPLICATION_SEQUENCE", f"{sequence}\n".encode()),
              ("SCHEMA_SEQUENCE", schema.encode()), ("mbdump/artist", b"fixture")]
    result = io.BytesIO()
    with tarfile.open(mode="w:bz2", fileobj=result) as out:
        for name, content in values:
            entry = tarfile.TarInfo(name)
            entry.size = len(content)
            out.addfile(entry, io.BytesIO(content))
    return result.getvalue()


class CatalogSeed(unittest.TestCase):
    def setUp(self):
        scope = tempfile.TemporaryDirectory(prefix="soundq-seed-")
        self.addCleanup(scope.cleanup)
        self.root = Path(scope.name).resolve()
        self.args = SimpleNamespace(root=self.root, snapshot="20260217-020304", keyring=self.root / "public.gpg",
                                    fetch=True, local=True, nfs_source=None, replica=False)
        self.args.keyring.write_bytes(b"public fixture")
        self.marker = self.root / ".soundq-catalog"
        self.marker.write_bytes(b"soundq-catalog-v1\n")
        self.folder = self.root / self.args.snapshot
        self.core = archive()
        self.expected = hashlib.sha256(self.core).hexdigest()
        self.payloads = {"SHA256SUMS": (self.expected + " *mbdump.tar.bz2\n").encode(),
                         "SHA256SUMS.asc": b"fixture", seed.CORE: self.core}
        self.downloads = []
        self.signer = seed.SIGNER

    def tool(self, argv, **kwargs):
        if argv[0] == "gpgv":
            self.assertEqual(kwargs["input"], self.payloads["SHA256SUMS"])
            self.assertEqual(argv[-1], "-")
            return subprocess.CompletedProcess(argv, 0, f"[GNUPG:] VALIDSIG {self.signer} now\n".encode())
        self.assertEqual(argv[0], "curl")
        name = argv[-1].rsplit("/", 1)[1]
        self.assertEqual(argv[-1], seed.BASE + self.args.snapshot + "/" + name)
        self.downloads.append(name)
        dest = Path(argv[argv.index("--output") + 1])
        data = self.payloads[name]
        if dest.exists():
            self.assertIn("--continue-at", argv)
            with dest.open("ab") as out:
                out.write(data[dest.stat().st_size:])
            return subprocess.CompletedProcess(argv, 0, b"206")
        dest.write_bytes(data)
        return subprocess.CompletedProcess(argv, 0, b"200")

    def test_resume_then_offline_verification(self):
        self.folder.mkdir()
        (self.folder / (seed.CORE + ".part")).write_bytes(self.core[:16])
        with patch.object(seed.subprocess, "run", self.tool):
            result = seed.run(self.args)
            self.assertEqual((result["sequence"], result["sha256"]), (217, self.expected))
            self.assertEqual((self.folder / seed.CORE).read_bytes(), self.core)
            self.args.fetch = False
            self.assertEqual(seed.run(self.args), result)
        self.assertEqual(self.downloads, ["SHA256SUMS", "SHA256SUMS.asc", seed.CORE])

    def test_export_starts_before_database_clock_crosses_the_next_second(self):
        self.args.snapshot = "20261229-002558"
        stamp = "2026-12-29 00:25:59.69498+00"
        data = archive(timestamp=stamp)
        self.payloads[seed.CORE] = data
        self.payloads["SHA256SUMS"] = f"{hashlib.sha256(data).hexdigest()} *{seed.CORE}\n".encode()
        with patch.object(seed.subprocess, "run", self.tool):
            receipt = seed.run(self.args)
            self.assertEqual(receipt["timestamp"], stamp)
            self.args.fetch = False
            self.assertEqual(seed.run(self.args), receipt)

    def test_trimmed_database_clock_keeps_microsecond_precision(self):
        for suffix, micros in (("+00", 0), (".7+00", 700000), (".00001+00:00", 10), (".123456Z", 123456)):
            with self.subTest(suffix=suffix):
                parsed = seed.export_timestamp("2026-02-17 02:03:04" + suffix)
                self.assertEqual(parsed.microsecond, micros)
                self.assertEqual(parsed.utcoffset().total_seconds(), 0)

    def test_wrong_day_negative_clock_or_larger_shift_not_published(self):
        for timestamp in ("2026-02-16 02:03:04+00", "2026-02-17 02:03:03.999999+00",
                          "2026-02-17 02:03:06+00", "2026-02-17 03:03:04+01", "2026-02-17 03:03:04+01:00",
                          "2026-02-17 02:03:04.1234567+00", "2026-02-17 02:03:04"):
            with self.subTest(timestamp=timestamp):
                data = archive(timestamp=timestamp)
                self.payloads[seed.CORE] = data
                self.payloads["SHA256SUMS"] = f"{hashlib.sha256(data).hexdigest()} *{seed.CORE}\n".encode()
                with patch.object(seed.subprocess, "run", self.tool), self.assertRaisesRegex(ValueError, "timestamp"):
                    seed.run(self.args)
                self.assertFalse((self.folder / seed.CORE).exists())
                for name in ("SHA256SUMS", "SHA256SUMS.asc", seed.CORE + ".part"):
                    (self.folder / name).unlink()

    def test_fully_transferred_part_is_verified_before_resuming(self):
        self.folder.mkdir()
        partial = self.folder / (seed.CORE + ".part")
        partial.write_bytes(self.core)
        with patch.object(seed.subprocess, "run", self.tool):
            receipt = seed.run(self.args)
        self.assertEqual(receipt["sha256"], self.expected)
        self.assertEqual(self.downloads, ["SHA256SUMS", "SHA256SUMS.asc"])
        self.assertFalse(partial.exists())

    def prepare_mirror(self, different=False):
        self.args.replica = True
        names = ["mbdump-" + name + ".tar.bz2" for name in
                 ("derived", "cover-art-archive", "event-art-archive", "stats")]
        for name in names:
            self.payloads[name] = archive(sequence=218) if different and name == names[-1] else self.core
            digest = hashlib.sha256(self.payloads[name]).hexdigest()
            self.payloads["SHA256SUMS"] += (digest + " *" + name + "\n").encode()
        return names

    def test_replica_set_resumes_an_interrupted_supplement(self):
        supplements = self.prepare_mirror()
        self.folder.mkdir()
        (self.folder / (supplements[0] + ".part")).write_bytes(self.core[:42])
        with patch.object(seed.subprocess, "run", self.tool):
            receipt = seed.run(self.args)
            self.assertEqual(list(receipt["archives"]), [seed.CORE, *supplements])
            self.args.fetch = False
            self.assertEqual(seed.run(self.args), receipt)
            self.assertEqual(self.downloads, ["SHA256SUMS", "SHA256SUMS.asc", seed.CORE, *supplements])
            (self.folder / supplements[0]).write_bytes(b"broken")
            with self.assertRaisesRegex(ValueError, "digest"):
                seed.run(self.args)

    def test_mirror_sequence_must_agree_even_with_signed_digests(self):
        supplements = self.prepare_mirror(different=True)
        with patch.object(seed.subprocess, "run", self.tool), self.assertRaisesRegex(ValueError, "watermark"):
            seed.run(self.args)
        self.assertFalse((self.folder / supplements[-1]).exists())

    def test_no_mirror_without_all_required_digests(self):
        self.args.replica = True
        with patch.object(seed.subprocess, "run", self.tool), self.assertRaisesRegex(ValueError, "digest"):
            seed.run(self.args)
        self.assertNotIn(seed.CORE, self.downloads)

    def test_partial_start_and_nfs_writer_lock(self):
        # Linux NFS emulates flock as byte-range locks: exclusive needs a
        # writable regular file, not an O_RDONLY directory descriptor.
        self.folder.mkdir()
        (self.folder / (seed.CORE + ".part")).touch()
        lock = self.folder / ".catalog.lock"
        with lock.open("w+") as held, patch.object(seed.subprocess, "run", self.tool):
            seed.fcntl.flock(held.fileno(), seed.fcntl.LOCK_EX | seed.fcntl.LOCK_NB)
            with self.assertRaises(BlockingIOError):
                seed.run(self.args)
            self.assertFalse(self.downloads)
        with patch.object(seed.subprocess, "run", self.tool):
            result = seed.run(self.args)
            self.assertEqual(result["sha256"], self.expected)
            lock.unlink()
            self.args.fetch = False
            self.assertEqual(seed.run(self.args), result)
            self.assertFalse(lock.exists(), "offline verification must not require a writable volume")

    def test_no_lock_alias_or_bare_file_resume(self):
        self.folder.mkdir()
        lock = self.folder / ".catalog.lock"
        lock.symlink_to(self.marker)
        with patch.object(seed.subprocess, "run", self.tool), self.assertRaises((ValueError, OSError)):
            seed.run(self.args)
        self.assertFalse(self.downloads)
        lock.unlink()
        (self.folder / (seed.CORE + ".part")).symlink_to(self.marker)
        with patch.object(seed.subprocess, "run", self.tool), self.assertRaises((ValueError, OSError)):
            seed.run(self.args)
        self.assertNotIn(seed.CORE, self.downloads)
        self.assertEqual(self.marker.read_bytes(), b"soundq-catalog-v1\n")

    def test_wrong_signer_stops_before_core_download(self):
        self.signer = "A" * 40
        with patch.object(seed.subprocess, "run", self.tool), self.assertRaisesRegex(ValueError, "manifest"):
            seed.run(self.args)
        self.assertNotIn(seed.CORE, self.downloads)

    def test_bad_digest_does_not_publish_or_replace_other_snapshot(self):
        old = self.root / "20260214-000000"
        old.mkdir()
        (old / seed.CORE).write_bytes(b"known good")
        self.payloads[seed.CORE] = b"incomplete"
        with patch.object(seed.subprocess, "run", self.tool), self.assertRaisesRegex(ValueError, "digest"):
            seed.run(self.args)
        self.assertFalse((self.folder / seed.CORE).exists())
        self.assertEqual((old / seed.CORE).read_bytes(), b"known good")

    def test_changed_schema_fails_even_with_correct_digest(self):
        wrong = archive("32")
        path = self.root / "wrong"
        path.write_bytes(wrong)
        with self.assertRaisesRegex(ValueError, "schema"):
            seed.verify_archive(path, hashlib.sha256(wrong).hexdigest())

    def test_no_writes_on_unmounted_share_or_bad_marker(self):
        self.args.local = False
        self.args.nfs_source = "storage.invalid:/catalog"
        inv = {"filesystems": [{"target": str(self.root), "source": "elsewhere.invalid:/catalog",
                               "fstype": "nfs4", "options": "rw"}]}
        with patch.object(seed.subprocess, "run", return_value=SimpleNamespace(stdout=json.dumps(inv))), \
                self.assertRaisesRegex(ValueError, "NFS"):
            seed.run(self.args)
        self.args.local = True
        self.args.nfs_source = None
        self.marker.write_bytes(b"other volume")
        with self.assertRaisesRegex(ValueError, "marker"):
            seed.run(self.args)
        self.assertFalse(self.folder.exists())

    def test_wrong_release_or_directory_alias_refused(self):
        for bad in ("latest", "20260230-000000", "../20260217-020304", "20260217-zzzzzz"):
            with self.assertRaises(ValueError):
                seed.check_release(bad)
        self.folder.symlink_to(self.root, target_is_directory=True)
        with patch.object(seed.subprocess, "run", self.tool), self.assertRaises(ValueError):
            seed.run(self.args)
        self.assertFalse(self.downloads)


if __name__ == "__main__":
    unittest.main()
