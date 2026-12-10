#!/usr/bin/env python3
"""Offline cache-admission controls. No SDK bytes or network access required."""
import hashlib
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import ci_robolectric_sdk as sdk


class NativeSdkTest(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name).resolve()
        self.output = self.root / 'cursor'
        self.output.mkdir()
        self.native = self.root / 'native-robolectric-cache'
        self.compose = self.root / 'compose-robolectric-cache'
        self.api34, self.api35 = sdk.SDK_PINS
        self.data = {v: os.urandom(47) for v in sdk.SDK_PINS}
        self.enter(patch.object(sdk, 'SDK_PINS', {
            v: (len(b), hashlib.sha512(b).hexdigest()) for v, b in self.data.items()}))
        self.enter(patch.dict(os.environ, RUNNER_ENVIRONMENT='github-hosted', RUNNER_TEMP=str(self.root),
                              NATIVE_CACHE_KEY='native', NATIVE_CACHE_LOOKUP='', NATIVE_CACHE_RESTORED='',
                              COMPOSE_CACHE_KEY='compose', COMPOSE_CACHE_LOOKUP='', COMPOSE_CACHE_RESTORED=''))
        self.requests = []

        def download(version, jar, _size):
            self.requests.append(version)
            jar.write_bytes(self.data[version])
        self.fetch = self.enter(patch.object(sdk, 'download', side_effect=download))

    def enter(self, context):
        self.addCleanup(context.stop)
        return context.start()

    def hit(self, prefix):
        os.environ[prefix + '_CACHE_LOOKUP'] = os.environ[prefix + '_CACHE_RESTORED'] = 'true'

    def seed(self, root, version):
        root.mkdir(parents=True, exist_ok=True)
        jar = root / sdk.jar_name(version)
        jar.write_bytes(self.data[version])
        return jar

    def admitted(self, requests):
        ready = sdk.stage_sdk(self.output)
        self.assertEqual(self.native, ready)
        self.assertEqual(requests, self.requests)
        self.assertEqual({sdk.jar_name(v): b for v, b in self.data.items()},
                         {p.name: p.read_bytes() for p in ready.iterdir()})
        self.assertTrue(all(p.stat().st_mode & 0o777 == 0o400 for p in ready.iterdir()))
        self.assertEqual([], list(self.output.iterdir()))

    def refused(self, reason):
        with self.assertRaisesRegex((SystemExit, OSError), reason):
            sdk.stage_sdk(self.output)
        self.assertFalse(self.requests)
        self.assertEqual([], list(self.output.iterdir()))

    def test_cold_start_then_complete_native_hit(self):
        self.admitted([self.api34, self.api35])
        self.requests.clear()
        self.hit('NATIVE')
        self.admitted([])

    def test_compose_bootstraps_only_runtime(self):
        self.hit('COMPOSE')
        self.seed(self.compose / 'verified/sdk', self.api34)
        self.admitted([self.api35])

    def test_known_entry_not_retrieved_or_missing_never_fetches(self):
        for prefix in ('NATIVE', 'COMPOSE'):
            with self.subTest(prefix=prefix), patch.dict(os.environ):
                self.hit(prefix)
                self.refused('root missing')
                os.environ[prefix + '_CACHE_RESTORED'] = ''
                self.refused('incomplete exact cache')
                os.environ[prefix + '_CACHE_KEY'] = ''
                self.refused('incomplete exact cache')

    def test_unexpected_root_on_miss_never_fetches(self):
        for root in (self.native, self.compose):
            root.mkdir()
            self.refused('unexpected cache tree')
            root.rmdir()

    def test_native_inventory_must_be_exact_no_fallback(self):
        self.hit('NATIVE')
        self.seed(self.native, self.api34)
        self.refused('inventory')
        jar = self.seed(self.native, self.api35)
        extra = self.native / 'extra'
        extra.touch()
        self.refused('inventory')
        extra.unlink()
        jar.write_bytes(b'0' * len(self.data[self.api35]))
        self.refused('SHA-512 mismatch')

    def test_corrupt_or_linked_donor_never_requests_compile_resources(self):
        self.hit('COMPOSE')
        folder = self.compose / 'verified/sdk'
        jar = self.seed(folder, self.api34)
        jar.write_bytes(b'0' * len(self.data[self.api34]))
        self.refused('SHA-512 mismatch')
        jar.write_bytes(self.data[self.api34])
        elsewhere = self.root / 'elsewhere'
        folder.rename(elsewhere)
        folder.symlink_to(elsewhere)
        self.refused('invalid file')
        self.assertFalse(self.native.exists())

    def test_refused_compile_resource_does_not_publish_partial_pair(self):
        self.hit('COMPOSE')
        self.seed(self.compose / 'verified/sdk', self.api34)
        self.fetch.side_effect = SystemExit('HTTP 429')
        with self.assertRaisesRegex(SystemExit, 'HTTP 429'):
            sdk.stage_sdk(self.output)
        self.assertEqual([self.api35], [c.args[0] for c in self.fetch.call_args_list])
        self.assertFalse(self.native.exists())
        self.assertEqual([], list(self.output.iterdir()))

    def test_donor_lookup_matches_compose_producer_exactly(self):
        workflow = (Path(__file__).resolve().parents[2] / '.github/workflows/native-clients.yml').read_text()

        def step(step_id):
            marker = f'        id: {step_id}\n'
            self.assertEqual(1, workflow.count(marker))
            return workflow.split(marker)[1].split('      - ')[0]

        def identity(body):
            return [s.strip() for s in body.splitlines() if s.strip().startswith(('key:', 'path:'))]

        self.assertEqual(identity(step('compose-robolectric-lookup')), identity(step('donor-lookup')))
        for lookup, restore in [('donor-lookup', 'donor-restore'), ('native-sdk-lookup', 'native-sdk-restore')]:
            self.assertIn('lookup-only: true', step(lookup))
            self.assertIn(f"if: steps.{lookup}.outputs.cache-hit == 'true'", step(restore))
            self.assertIn('fail-on-cache-miss: true', step(restore))
            self.assertNotIn('restore-keys:', step(restore) + step(lookup))
        self.assertIn('NATIVE_SDK_DIR: ${{ steps.native-sdk.outputs.stage }}', workflow)

    def test_non_hosted_runner_cannot_own_stage(self):
        os.environ['RUNNER_ENVIRONMENT'] = 'self-hosted'
        self.refused('hosted job')


if __name__ == '__main__':
    unittest.main()
