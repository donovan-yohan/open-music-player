#!/usr/bin/env python3
"""Finite POSIX lifecycle controls; no Gradle, SDK, network or native oracle.

Real helpers model a launcher, setsid daemon and separately grouped worker.
Failure injection only selects the existing spawn/wait/receipt boundaries.
"""
import importlib.util
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import Mock, patch

RUNNER = Path(__file__).with_name('android_presentation_regressions.py')
HELPER = r'''
import json, os, pathlib, signal, subprocess, sys, time
role, record, mode = sys.argv[1:]
path = pathlib.Path(record)
with path.open('a') as f:
    f.write(json.dumps({'role':role,'pid':os.getpid(),'pgid':os.getpgrp()})+'\n')
child = None
def stop(signum, frame):
    raise SystemExit(0)
signal.signal(signal.SIGTERM, stop)
try:
    if role != 'worker':
        child = subprocess.Popen([sys.executable, __file__, 'daemon' if role == 'launcher' else 'worker', record, mode], start_new_session=True)
    if role == 'launcher' and mode == 'finish':
        deadline = time.monotonic()+5
        while len(path.read_text().splitlines()) < 3 and time.monotonic() < deadline:
            time.sleep(.01)
        # Model a detached daemon surviving a normally completed launcher.
        child = None
    else:
        time.sleep(15)
finally:
    if child is not None:
        child.terminate()
        try:
            child.wait(timeout=2)
        except subprocess.TimeoutExpired:
            child.kill(); child.wait(timeout=2)
'''


def load_runner(path=RUNNER):
    spec = importlib.util.spec_from_file_location('presentation_lifecycle_target', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


class LifecycleTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='presentation-lifetime-')
        self.addCleanup(self.tmp.cleanup)
        self.work = Path(self.tmp.name)
        self.root = self.work / 'source'
        (self.root / 'native/android').mkdir(parents=True)
        self.helper = self.work / 'helper.py'
        self.helper.write_text(HELPER)
        self.record = self.work / 'identities.jsonl'
        self.runner = load_runner()
        self.real_popen = subprocess.Popen
        self.processes = []
        self.boundary_events = []
        self.addCleanup(self.rescue)

    def rows(self):
        return [json.loads(line) for line in self.record.read_text().splitlines()] if self.record.exists() else []

    def ready(self):
        deadline = time.monotonic() + 5
        while len(self.rows()) < 3 and time.monotonic() < deadline:
            time.sleep(.01)
        self.assertEqual(len(self.rows()), 3, 'real detached topology must be reached')

    def rescue(self):
        # Exact fixture PIDs only; reclaim predecessor leaks after observing RED.
        for row in reversed(self.rows()):
            if alive(row['pid']):
                try:
                    os.kill(row['pid'], signal.SIGTERM)
                except ProcessLookupError:
                    pass
        for proc in self.processes:
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill(); proc.wait(timeout=3)
        deadline = time.monotonic() + 3
        while any(alive(r['pid']) for r in self.rows()) and time.monotonic() < deadline:
            time.sleep(.02)
        evidence = os.environ.get('SOUNDQ_LIFECYCLE_EVIDENCE_DIR')
        if evidence:
            destination = Path(evidence)
            destination.mkdir(parents=True, exist_ok=True)
            release_paths = list((self.work / 'output').glob('*/release.json'))
            if (self.work / 'release.json').exists():
                release_paths.append(self.work / 'release.json')
            releases = [json.loads(p.read_text()) for p in release_paths]
            (destination / (self._testMethodName + '.json')).write_text(json.dumps({
                'helpers': self.rows(), 'boundary_events': self.boundary_events,
                'runner_releases': releases,
                'remaining_after_fixture_rescue': [r for r in self.rows() if alive(r['pid'])]}, indent=2)+'\n')

    def invoke(self, event='timeout', mode='hold'):
        def spawn(argv, **kwargs):
            if argv[0] != 'lifecycle-gradle':
                return self.real_popen(argv, **kwargs)
            proc = self.real_popen([sys.executable, str(self.helper), 'launcher', str(self.record), mode], **kwargs)
            self.processes.append(proc)
            self.ready()
            wait = proc.wait
            def bounded_wait(timeout=None):
                if timeout == 300 or timeout is not None and timeout <= .25:
                    if event == 'interrupt':
                        signal.raise_signal(signal.SIGINT)
                    return wait(timeout=.2)
                return wait(timeout=timeout)
            proc.wait = bounded_wait
            return proc
        with patch.object(self.runner, 'WAIT_SECONDS', .2, create=True), patch.object(self.runner.shutil, 'which', return_value='lifecycle-gradle'), patch.object(self.runner.subprocess, 'Popen', side_effect=spawn):
            return self.runner.run(self.root, self.work / 'output')

    def assert_released(self):
        rows = self.rows()
        self.assertEqual(len(rows), 3)
        self.assertEqual(len({r['pgid'] for r in rows}), 3, 'daemon and worker really detach')
        self.assertEqual([r['role'] for r in rows if alive(r['pid'])], [], 'owned detached processes must be absent synchronously')

    def test_transient_launcher_snapshot_omission_is_reobserved(self):
        # A launcher exec publishes a fresh environment, independently of a
        # process-list snapshot. Hold that real publication at the first ps
        # boundary; never synthesize a process row or a liveness result.
        real_owned = self.runner.owned_processes
        snapshots = []
        def spawn(argv, **kwargs):
            if argv[0] != 'lifecycle-gradle':
                return self.real_popen(argv, **kwargs)
            env = dict(kwargs['env'])
            owner = env.pop(self.runner.OWNER_ENV)
            kwargs['env'] = env
            code = '''import os, pathlib, sys, time
release=pathlib.Path(sys.argv[1])
release.with_suffix('.ready').touch()
while not release.exists(): time.sleep(.005)
env=dict(os.environ);env[sys.argv[2]]=sys.argv[3]
os.execve(sys.executable,[sys.executable,*sys.argv[4:]],env)
'''
            release = self.work / 'exec-release'
            proc = self.real_popen([sys.executable, '-c', code, str(release),
                self.runner.OWNER_ENV, owner, str(self.helper), 'launcher', str(self.record), 'hold'], **kwargs)
            self.processes.append(proc)
            deadline = time.monotonic() + 3
            while not release.with_suffix('.ready').exists() and time.monotonic() < deadline:
                time.sleep(.005)
            self.assertTrue(release.with_suffix('.ready').exists())
            return proc
        def observe(owner, deadline=None):
            rows = real_owned(owner, deadline)
            if not snapshots:
                self.assertIsNone(self.processes[0].poll(), 'unpublished launcher really lives')
                self.assertNotIn(self.processes[0].pid, [r['pid'] for r in rows])
                (self.work / 'exec-release').touch()
                self.ready()
            snapshots.append(rows)
            self.boundary_events.append({'phase': 'ownership-snapshot', 'rows': rows})
            return rows
        with patch.object(self.runner.shutil, 'which', return_value='lifecycle-gradle'), \
                patch.object(self.runner.subprocess, 'Popen', side_effect=spawn), \
                patch.object(self.runner, 'owned_processes', side_effect=observe), \
                patch.object(self.runner, 'WAIT_SECONDS', .2):
            receipt = self.runner.run(self.root, self.work / 'output')
        self.assertIn('TimeoutExpired', receipt['error'], 'fresh ownership publication must be reconciled')
        self.assertTrue(any(r['pid'] == self.processes[0].pid for rows in snapshots for r in rows))
        self.assert_released()

    def test_launcher_exit_during_ownership_snapshot(self):
        # ps enumerates PIDs and reads their environments separately. Hold the
        # real snapshot at its consumer boundary while a positively observed
        # launcher exits: the captured row must not be confused with its later
        # liveness. Detached descendants still require synchronous cleanup.
        original = self.runner.owned_processes
        observed = []
        def exiting_snapshot(owner, deadline=None):
            rows = original(owner, deadline)
            if not observed:
                self.ready()
                observed.extend(rows)
                launcher = self.processes[0]
                launcher.send_signal(signal.SIGTERM)
                launcher.wait(timeout=3)
            return rows
        with patch.object(self.runner, 'owned_processes', side_effect=exiting_snapshot):
            receipt = self.invoke()
        self.assertTrue(observed)
        self.assertIn('exact nonempty', receipt['error'])
        self.assert_released()

    def test_short_lived_launcher_exit_between_snapshot_and_poll(self):
        # The launcher first publishes its owner, then really execs a terminal
        # phase without it. Capture a genuine live poll before releasing exit;
        # its returned liveness is already stale at the consumer boundary.
        real_owned = self.runner.owned_processes
        observations = []
        def spawn(argv, **kwargs):
            if argv[0] != 'lifecycle-gradle':
                return self.real_popen(argv, **kwargs)
            # exec preserves PID and publishes each actual environment.
            published, terminal, release = [self.work / n for n in ('published', 'terminal', 'exit')]
            last = "import pathlib,time; p=pathlib.Path(" + repr(str(terminal)) + ");p.touch();\nwhile not pathlib.Path(" + repr(str(release)) + ").exists():time.sleep(.005)"
            first = "import os,pathlib,sys,time; p=pathlib.Path(" + repr(str(published)) + ");p.touch();\nwhile p.exists():time.sleep(.005)\nenv=dict(os.environ);env.pop(" + repr(self.runner.OWNER_ENV) + ");os.execve(sys.executable,[sys.executable,'-c'," + repr(last) + "],env)"
            proc = self.real_popen([sys.executable, '-c', first], **kwargs)
            self.processes.append(proc)
            deadline = time.monotonic() + 3
            while not published.exists() and time.monotonic() < deadline:
                time.sleep(.005)
            rows = real_owned(kwargs['env'][self.runner.OWNER_ENV])
            self.assertTrue(any(r['pid'] == proc.pid for r in rows))
            published.unlink()
            while not terminal.exists() and time.monotonic() < deadline:
                time.sleep(.005)
            self.assertTrue(terminal.exists())
            poll = proc.poll
            def exiting_poll():
                result = poll()
                if result is None and not release.exists():
                    release.touch()
                    proc.wait(timeout=3)
                    self.boundary_events.append({'phase': 'exit-after-live-poll',
                        'pid': proc.pid, 'poll_result': result, 'exit_code': proc.returncode})
                return result
            proc.poll = exiting_poll
            return proc
        def observe(owner, deadline=None):
            rows = real_owned(owner, deadline)
            observations.append(rows)
            return rows
        with patch.object(self.runner.subprocess, 'Popen', side_effect=spawn), \
                patch.object(self.runner, 'owned_processes', side_effect=observe):
            with (self.work / 'launcher.log').open('w') as log:
                code = self.runner.run_invocation(['lifecycle-gradle'], self.work, os.environ, log, self.work)
        self.assertEqual(code, 0)
        self.assertTrue(observations)
        self.assertFalse(alive(self.processes[0].pid))
        self.assertTrue(json.loads((self.work / 'release.json').read_text())['released'])

    def test_reobservation_failure_preserves_primary_and_secondary_receipts(self):
        original = self.runner.owned_processes
        reads = []
        primary = OSError('second ownership observation refused')
        def observe(owner, deadline=None):
            rows = original(owner, deadline)
            reads.append(rows)
            if len(reads) == 1:
                return [r for r in rows if r['pid'] != self.processes[0].pid]
            raise primary
        with patch.object(self.runner, 'owned_processes', side_effect=observe):
            receipt = self.invoke()
        self.assertIn('second ownership observation refused', receipt['error'])
        self.assertIn('Cleanup failed: OSError: second ownership observation refused', receipt['secondary_errors'])
        release = json.loads((self.work / 'output/green/release.json').read_text())
        self.assertFalse(release['released'])
        self.assertIn('second ownership observation refused', release['cleanup_error'])

    def test_live_launcher_with_persistently_hidden_owner_is_refused(self):
        real_run = subprocess.run
        def hide_launcher(argv, **kwargs):
            result = real_run(argv, **kwargs)
            if argv[0] == 'ps' and 'axeww' in argv:
                pid = str(self.processes[0].pid)
                result.stdout = '\n'.join(' '.join(word for word in line.split()
                    if not word.startswith(self.runner.OWNER_ENV + '='))
                    if line.split() and line.split()[0] == pid else line
                    for line in result.stdout.splitlines())
            return result
        with patch.object(self.runner.subprocess, 'run', side_effect=hide_launcher):
            receipt = self.invoke()
        self.assertIn('Live launcher ownership unavailable', receipt['error'])
        release = json.loads((self.work / 'output/green/release.json').read_text())
        self.assertFalse(release['released'])
        self.assertTrue(any(alive(r['pid']) for r in self.rows()))

    def exercise_hidden_generation(self, transition):
        # A recorded worker execs a terminal phase without its ownership token.
        # Change its real state only after ps captured a live structural row.
        script = self.work / 'phase.py'
        script.write_text("""import os, sys
from pathlib import Path
root, key, phase = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
(root / phase).touch()
command = sys.stdin.readline().strip()
if command != 'exit':
    env = dict(os.environ)
    if command == 'hidden': env['PREVIOUS_OWNER'] = env.pop(key)
    elif command == 'restored': env[key] = env.pop('PREVIOUS_OWNER')
    else: sys.exit(2)
    os.execve(sys.executable, [sys.executable, __file__, str(root), key, command], env)
""")
        owner = self.runner.uuid.uuid4().hex
        key = self.runner.OWNER_ENV
        worker = self.real_popen([sys.executable, str(script), str(self.work), key, 'visible'],
            stdin=subprocess.PIPE, text=True, env=dict(os.environ, **{key: owner}), start_new_session=True)
        pipe = worker.stdin
        assert pipe is not None
        def rescue():
            if worker.poll() is None:
                worker.kill()
            worker.wait(timeout=3)
            pipe.close()
        self.addCleanup(rescue)
        def wait_phase(name):
            deadline = time.monotonic() + 3
            while not (self.work / name).exists() and time.monotonic() < deadline:
                time.sleep(.005)
            self.assertTrue((self.work / name).exists(), name)
        def command(name):
            pipe.write(name + '\n'); pipe.flush()
        wait_phase('visible')
        original = self.runner.recorded_processes
        row, = self.runner.owned_processes(owner)
        self.assertEqual(row['pid'], worker.pid)
        command('hidden'); wait_phase('hidden')
        self.assertEqual(self.runner.owned_processes(owner), [])
        launcher = self.real_popen([sys.executable, '-c', 'pass'])
        launcher.wait(timeout=3)
        states, signals = [], []
        def observe(identities, deadline=None):
            rows = original(identities, deadline)
            states.append([r['state'] for r in rows])
            if len(states) == 1:
                self.assertEqual(len(rows), 1)
                self.assertFalse(rows[0]['state'].startswith('Z'))
                if transition == 'restored':
                    command('restored'); wait_phase('restored')
                elif transition in {'retired', 'late'}:
                    command('exit'); worker.wait(timeout=3)
                elif transition == 'zombie':
                    command('exit')  # Don't reap until the runner sees the real zombie.
                    deadline = time.monotonic() + 3
                    while not original([row])[0]['state'].startswith('Z'):
                        self.assertLess(time.monotonic(), deadline)
                        time.sleep(.005)
            elif any(r['state'].startswith('Z') for r in rows):
                worker.wait(timeout=3)
            return rows
        real_kill = os.kill
        def checked_kill(pid, sig):
            signals.append((pid, sig))
            self.assertEqual(transition, 'restored')
            self.assertEqual(self.runner.owned_processes(owner)[0]['started'], row['started'])
            self.assertEqual(pid, worker.pid)
            return real_kill(pid, sig)
        state: dict = dict(identities=[row], remaining=None, released=False)
        with patch.object(self.runner, 'recorded_processes', side_effect=observe), \
                patch.object(self.runner.os, 'kill', side_effect=checked_kill), \
                patch.object(self.runner, 'time', wraps=time) as clock:
            # Advance only the drain clock, after the repeat has returned.
            clock.monotonic.side_effect = lambda: time.monotonic() + (8 if transition == 'late' and len(states) == 2 else 0)
            if transition == 'late':
                with self.assertRaisesRegex(RuntimeError, 'cleanup deadline exceeded'):
                    self.runner.drain_owned(launcher, owner, state)
                self.assertFalse(state['released'])
                self.assertEqual(states[1:], [[]])
            elif transition == 'persistent':
                with self.assertRaisesRegex(RuntimeError, 'ownership visibility unavailable'):
                    self.runner.drain_owned(launcher, owner, state)
                self.assertIsNone(worker.poll())
                self.assertFalse(state['released'])
                self.assertEqual(state['remaining'][0]['pid'], worker.pid)
                self.assertEqual(len(states), 2)
            else:
                self.runner.drain_owned(launcher, owner, state)
                self.assertTrue(state['released'])
                self.assertEqual(state['remaining'], [])
                self.assertEqual(states[-1], [])
        self.assertEqual(signals, [(worker.pid, signal.SIGTERM)] if transition == 'restored' else [])
        if transition == 'zombie':
            self.assertTrue(any(s.startswith('Z') for sample in states for s in sample))

    def test_hidden_worker_retires_before_second_inventory(self):
        self.exercise_hidden_generation('retired')

    def test_hidden_worker_republishes_before_second_inventory(self):
        self.exercise_hidden_generation('restored')

    def test_hidden_worker_remains_unverified(self):
        self.exercise_hidden_generation('persistent')

    def test_hidden_worker_recheck_cannot_extend_cleanup_deadline(self):
        self.exercise_hidden_generation('late')

    def test_hidden_worker_must_be_reaped_after_exit(self):
        self.exercise_hidden_generation('zombie')

    def deadline_schedule(self, script, *, wait_cost=0, honor_timeout=True):
        # Preserve both ps parsers. Only the clock, ps transport, launcher and
        # signal syscall are scripted; no fixture PID is ever signalled.
        owner, pid, start = 'deadline-fixture', 900001, 'Mon Jan 1 00:00:00 2024'
        now = 0.0
        reads, waits, sleeps, signals = [], [], [], []
        def advance(seconds):
            nonlocal now
            now += seconds
        def ps(argv, *, timeout, **kwargs):
            kind, visible, cost = script[len(reads)]
            self.assertEqual(kind, 'env' if 'axeww' in argv else 'struct')
            reads.append((now, timeout))
            if honor_timeout and cost > timeout:
                advance(timeout)
                raise subprocess.TimeoutExpired(argv, timeout)
            advance(cost)
            if kind == 'env':
                marker = kwargs['env']['SOUNDQ_PRESENTATION_ENUMERATION']
                output = f'1 0 1 {start} S ps SOUNDQ_PRESENTATION_ENUMERATION={marker}\n'
                if visible:
                    output += f'{pid} 1 {pid} {start} S worker {self.runner.OWNER_ENV}={owner}\n'
            else:
                output = f'{os.getpid()} {start} S\n'
                if visible:
                    output += f'{pid} {start} {visible}\n'
            return subprocess.CompletedProcess(argv, 0, output, '')
        def sleep(seconds):
            sleeps.append((now, seconds))
            advance(seconds)
        def wait(timeout):
            waits.append((now, timeout))
            advance(wait_cost)  # A completed wait can return to a late caller.
        state = dict(identities=[dict(pid=pid, started=start)], released=False, remaining=None)
        with patch.object(self.runner, 'time') as clock, \
                patch.object(self.runner.subprocess, 'run', side_effect=ps), \
                patch.object(self.runner.os, 'kill', side_effect=lambda p, s: signals.append((now, p, s))):
            clock.monotonic.side_effect = lambda: now
            clock.sleep.side_effect = sleep
            launcher = Mock()
            launcher.wait.side_effect = wait
            refusal = None
            try:
                self.runner.drain_owned(launcher, owner, state)
            except (RuntimeError, subprocess.TimeoutExpired) as error:
                refusal = str(error)
        self.assertEqual((signals, state['released']), ([], False), f'at +{now:.3f}s')
        self.assertRegex(refusal or '', 'cleanup deadline exceeded|timed out')
        for at, timeout in reads:
            self.assertGreater(timeout, 0)
            self.assertLessEqual(timeout, min(2, 8 - at))
        for at, timeout in waits + sleeps:
            self.assertGreater(timeout, 0)
            self.assertLessEqual(timeout, 8 - at)
        return len(reads), len(waits), len(sleeps)

    def test_deadline_restoration_cannot_authorize_a_late_signal(self):
        # Original schedule: restored at +7.6, revalidated at +9.5,
        # SIGKILL, then two absent snapshots and release at +9.7.
        script = [('env', False, 1.9), ('struct', 'S', 1.9),
                  ('env', True, 1.9), ('struct', 'S', 1.9), ('env', True, 1.9),
                  ('env', False, .075), ('struct', False, .075)]
        for honor in (True, False):  # bounded timeout OR delayed successful return
            with self.subTest(honor_timeout=honor):
                self.assertEqual(self.deadline_schedule(script, honor_timeout=honor), (5, 0, 0))

    def test_deadline_expired_empty_scan_cannot_launch_wait(self):
        self.assertEqual(self.deadline_schedule([('env', False, 8), ('struct', False, 0)],
                                                honor_timeout=False), (1, 0, 0))

    def test_deadline_late_launcher_wait_cannot_commit_release(self):
        # A delayed observer returns less than 10 ms before expiry: neither
        # the structural read nor launcher's wait may impose a timeout floor.
        self.assertEqual(self.deadline_schedule([('env', False, 7.995), ('struct', False, 0)],
                                                wait_cost=.01, honor_timeout=False), (2, 1, 0))

    def test_deadline_bounds_zombie_reap_sleep(self):
        self.assertEqual(self.deadline_schedule([('env', False, 7.99), ('struct', 'Z', 0),
                                                 ('env', False, 0), ('struct', False, 0)],
                                                honor_timeout=False), (2, 0, 1))

    def test_recorded_identity_requires_matching_start_before_signal(self):
        # A stale PID with a different start string is not authority over the
        # real fixture, even if it still carries this invocation's owner token.
        with tempfile.TemporaryFile() as log:
            owner = 'generation-fixture'
            proc = self.real_popen([sys.executable, '-c', 'import time;time.sleep(15)'],
                env=dict(os.environ, **{self.runner.OWNER_ENV: owner}), stdout=log,
                start_new_session=True)
            self.addCleanup(lambda: (proc.terminate(), proc.wait(timeout=3)) if proc.poll() is None else None)
            rows = self.runner.owned_processes(owner)
            row = next(r for r in rows if r['pid'] == proc.pid)
            stale = dict(row, started='different process generation')
            self.assertEqual(self.runner.recorded_processes([stale]), [])
            self.assertEqual(len(self.runner.recorded_processes([row])), 1)
            inventories = iter([[stale], [row]])
            real_kill = os.kill
            signalled = []
            def guarded_kill(pid, sig):
                signalled.append((pid, sig))
                return real_kill(pid, sig)
            def inventory(_owner, deadline=None):
                try:
                    return next(inventories)
                except StopIteration:
                    raise OSError('generation control complete')
            state = dict(identities=[], remaining=None, released=False)
            with patch.object(self.runner, 'owned_processes', side_effect=inventory), \
                    patch.object(self.runner.os, 'kill', side_effect=guarded_kill):
                with self.assertRaisesRegex(OSError, 'generation control complete'):
                    self.runner.drain_owned(proc, owner, state)
            self.assertEqual(signalled, [], 'PID equality alone cannot authorize signalling')
            self.assertFalse(state['released'])
            self.assertIsNone(proc.poll())

    def test_timeout_drains_detached_daemon_and_worker(self):
        receipt = self.invoke()
        self.assertFalse(receipt['passed'])
        self.assertIn('TimeoutExpired', receipt['error'])
        self.assert_released()

    def test_process_receipt_refusal_drains_every_owned_process(self):
        write = Path.write_text
        def refuse(path, *args, **kwargs):
            if path.name == 'process.json':
                raise OSError('process receipt refusal')
            return write(path, *args, **kwargs)
        with patch.object(Path, 'write_text', refuse):
            receipt = self.invoke()
        self.assertIn('OSError: process receipt refusal', receipt['error'])
        self.assert_released()

    def test_keyboard_interrupt_drains_before_propagation(self):
        with self.assertRaises(KeyboardInterrupt):
            self.invoke(event='interrupt')
        self.assert_released()

    def test_normal_launcher_finish_drains_detached_survivors(self):
        # XML is deliberately absent: this control qualifies release, not JUnit.
        receipt = self.invoke(mode='finish')
        self.assertIn('exact nonempty', receipt['error'])
        self.assert_released()

    def test_unrelated_child_survives_owned_cleanup(self):
        other = self.real_popen([sys.executable, '-c', 'import time;time.sleep(15)'], start_new_session=True)
        self.addCleanup(lambda: (other.terminate(), other.wait(timeout=3)) if other.poll() is None else None)
        self.invoke()
        self.assert_released()
        self.assertIsNone(other.poll())

    def test_unavailable_cleanup_never_claims_release(self):
        with patch.object(self.runner, 'owned_processes', side_effect=OSError('enumeration refused')):
            receipt = self.invoke(mode='finish')
        self.assertFalse(receipt['passed'])
        self.assertIn('enumeration refused', receipt['error'])
        release = json.loads((self.work / 'output/green/release.json').read_text())
        self.assertFalse(release['released'])
        self.assertIsNone(release['remaining'])

    def test_hidden_ownership_environment_never_claims_release(self):
        original_drain = self.runner.drain_owned
        real_run = subprocess.run
        observed = []

        def hide_owner(argv, **kwargs):
            result = real_run(argv, **kwargs)
            if argv[0] == 'ps' and 'axeww' in argv:
                result.stdout = '\n'.join(' '.join(
                    word for word in line.split()
                    if not word.startswith(self.runner.OWNER_ENV + '='))
                    for line in result.stdout.splitlines())
            return result

        def hidden_drain(proc, owner, state):
            observed.extend(state['identities'])
            with patch.object(self.runner.subprocess, 'run', side_effect=hide_owner):
                return original_drain(proc, owner, state)

        with patch.object(self.runner, 'drain_owned', side_effect=hidden_drain):
            receipt = self.invoke(mode='finish')
        release = json.loads((self.work / 'output/green/release.json').read_text())
        self.assertTrue(observed, 'ownership must be positively observed before visibility loss')
        self.assertFalse(receipt['passed'])
        self.assertFalse(release['released'], 'hidden environments cannot prove recorded child absence')
        self.assertIn('ownership visibility unavailable', receipt['error'])
        self.assertTrue(any(alive(row['pid']) for row in self.rows()),
            'fixture rescue, not unverified signalling, owns hidden children')

    def test_malformed_token_row_is_not_an_empty_inventory(self):
        owner = 'fixture-owner'
        result = subprocess.CompletedProcess([], 0,
            stdout='unparseable ' + self.runner.OWNER_ENV + '=' + owner + '\n', stderr='')
        with patch.object(self.runner.subprocess, 'run', return_value=result):
            with self.assertRaisesRegex(RuntimeError, 'Unusable process enumeration'):
                self.runner.owned_processes(owner)

    def test_successful_output_without_environments_is_unavailable(self):
        real_run = subprocess.run

        def strip_environments(argv, **kwargs):
            result = real_run(argv, **kwargs)
            if argv[0] == 'ps':
                result.stdout = '\n'.join(' '.join(
                    word for word in line.split() if not word.startswith(
                        ('SOUNDQ_PRESENTATION_ENUMERATION=', self.runner.OWNER_ENV + '=')))
                    for line in result.stdout.splitlines())
            return result

        with patch.object(self.runner.subprocess, 'run', side_effect=strip_environments):
            with self.assertRaisesRegex(RuntimeError, 'Process environment visibility unavailable'):
                self.runner.owned_processes('unowned-fixture')

    def test_genuinely_empty_owned_inventory_releases(self):
        with tempfile.TemporaryFile() as log:
            proc = self.real_popen([sys.executable, '-c', 'pass'], stdout=log)
            proc.wait(timeout=3)
            state = {'released': False, 'identities': [], 'remaining': None}
            self.runner.drain_owned(proc, 'completed-unowned-fixture', state)
        self.assertTrue(state['released'])
        self.assertEqual(state['remaining'], [])

    def test_primary_exception_survives_terminal_writer_refusal(self):
        write = Path.write_text
        def refuse(path, *args, **kwargs):
            if path.name == 'process.json':
                raise OSError('primary process receipt refusal')
            if path.name in {'release.json', 'results.json'}:
                raise RuntimeError('secondary writer refusal')
            return write(path, *args, **kwargs)
        with patch.object(Path, 'write_text', refuse):
            with self.assertRaisesRegex(OSError, 'primary process receipt refusal'):
                self.invoke()
        self.assert_released()


    def test_primary_exception_survives_cleanup_failure(self):
        with patch.object(self.runner, 'drain_owned', side_effect=RuntimeError('cleanup refusal')):
            receipt = self.invoke()
        self.assertIn('TimeoutExpired', receipt['error'])
        self.assertIn('cleanup refusal', ' '.join(receipt['secondary_errors']))
        release = json.loads((self.work / 'output/green/release.json').read_text())
        self.assertFalse(release['released'])


def run_controls(output):
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(LifecycleTests)
    with (output / 'lifecycle-tests.log').open('w') as stream:
        result = unittest.TextTestRunner(stream=stream, verbosity=2).run(suite)
    return {'passed': result.wasSuccessful(), 'tests': result.testsRun,
        'failures': len(result.failures), 'errors': len(result.errors),
        'skips': len(result.skipped)}


if __name__ == '__main__':
    unittest.main(verbosity=2)
