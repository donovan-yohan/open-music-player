"""Regression tests for the Flutter CI planner and required-check evidence."""

from contextlib import redirect_stderr, redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from textwrap import dedent
import unittest
from unittest.mock import patch

import ci_flutter as ci


class FlutterCITest(unittest.TestCase):
    def setUp(self):
        # Test Git writes must stay in the disposable fixture even if the
        # caller is reviewing the candidate with a throwaway index/object dir.
        routing = subprocess.check_output(["git", "rev-parse", "--local-env-vars"], text=True).splitlines()
        isolated = patch.dict(os.environ)
        isolated.start()
        self.addCleanup(isolated.stop)
        for variable in routing:
            os.environ.pop(variable, None)
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.client = self.root / "client"
        self.artifacts = self.root / "artifacts"
        self.artifacts.mkdir()
        self.run_git("init", "-q")
        self.assertEqual(self.run_git("rev-parse", "--show-toplevel").stdout.decode().strip(), str(self.root))
        self.vm = [f"test/{name}_test.dart" for name in ("a", "b", "c", "d", "e")]
        for path in self.vm:
            self.write_test(path)
        for path in ci.BROWSER_ONLY:
            self.write_test(path, "@TestOn('browser')\nlibrary;\n")
        self.run_git("add", "client")

    def run_git(self, *args):
        return subprocess.run(["git", *args], cwd=self.root, check=True, capture_output=True)

    def write_test(self, path, text="void main() {}\n"):
        file = self.client / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)

    def test_plan_is_complete_and_admits_future_nested_vm_file(self):
        future = "test/new dir/nested/new_test.dart"
        self.write_test(future)
        self.write_test("test/untracked_test.dart")
        self.write_test("test/helper.dart")
        self.run_git("add", f"client/{future}", "client/test/helper.dart")
        plan = ci.plan(self.client)
        self.assertEqual(ci.plan(self.client), plan)
        self.assertEqual(len(plan), ci.SHARD_COUNT)
        self.assertCountEqual([path for shard in plan for path in shard], self.vm + [future])
        self.assertTrue(all(plan))

    def test_browser_runs_each_vm_exception_and_propagates_failure(self):
        real_run = subprocess.run

        def run(argv, **kwargs):
            if argv[0] != "flutter":
                return real_run(argv, **kwargs)
            self.assertEqual(argv[1], "test")
            self.assertEqual(argv[argv.index("--platform") + 1], "chrome")
            self.assertCountEqual([arg for arg in argv if arg.endswith(".dart")], ci.BROWSER_ONLY)
            self.assertTrue(kwargs["check"])
            raise subprocess.CalledProcessError(1, argv)

        with patch.object(ci.subprocess, "run", run), self.assertRaises(subprocess.CalledProcessError):
            ci.run_browser(self.client)

    def test_browser_exception_does_not_hide_a_vm_test_or_stale_path(self):
        for path in sorted(ci.BROWSER_ONLY):
            with self.subTest(path=path):
                self.write_test(path)
                with self.assertRaisesRegex(ValueError, "browser-only"):
                    ci.plan(self.client)
                self.run_git("rm", "-f", f"client/{path}")
                with self.assertRaisesRegex(ValueError, "browser-only"):
                    ci.plan(self.client)
                self.write_test(path, "@TestOn('browser')\nlibrary;\n")
                self.run_git("add", f"client/{path}")

    def report(self, files):
        events = [{"type": "start", "protocolVersion": "0.1.1"},
                  {"type": "allSuites", "count": len(files)}]
        for index, path in enumerate(files):
            events.extend([
                {"type": "suite", "suite": {"id": index, "path": str(self.client / path), "platform": "vm"}},
                {"type": "testStart", "test": {"id": index, "suiteID": index, "name": "a case"}},
                {"type": "testDone", "testID": index, "result": "success", "hidden": False, "skipped": False},
            ])
        events.append({"type": "done", "success": True})
        return events

    def write_artifacts(self):
        for index, files in enumerate(ci.plan(self.client)):
            at = self.artifacts / f"client-vm-shard-{index}"
            at.mkdir()
            self.write_report(at, self.report(files))
            covered = {1: index, index + 2: 1, 20: 0}
            (at / "lcov.info").write_text("SF:lib/demo.dart\n" + "".join(
                f"DA:{line},{hits}\n" for line, hits in covered.items()
            ) + f"LF:3\nLH:{sum(hits > 0 for hits in covered.values())}\nend_of_record\n")
            self.seal(at, index)

    @staticmethod
    def write_report(at, events):
        (at / "machine.jsonl").write_text("one non-event diagnostic\n" + "".join(json.dumps(e) + "\n" for e in events))

    def seal(self, at, index):
        receipt = {"sha": "a" * 40, "run_id": "7", "shard": index, "client_root": str(self.client),
                   "sha256": {name: hashlib.sha256((at / name).read_bytes()).hexdigest()
                              for name in ("machine.jsonl", "lcov.info")}}
        (at / "receipt.json").write_text(json.dumps(receipt) + "\n")

    def join(self):
        return ci.collect(self.client, self.artifacts, "a" * 40, "7")

    def test_joins_actual_lcov_keys_and_sums_hits(self):
        self.write_artifacts()
        coverage, passed, skipped = self.join()
        self.assertEqual(coverage, {"lib/demo.dart": {1: 6, 2: 1, 3: 1, 4: 1, 5: 1, 20: 0}})
        self.assertEqual((passed, skipped), (len(self.vm), 0))
        output = self.root / "merged.info"
        ci.write_lcov(output, coverage)
        self.assertEqual(ci.read_lcov(output), coverage)
        self.assertIn("LF:6\nLH:5\nend_of_record\n", output.read_text())

    def test_missing_or_unexpected_shard_is_not_a_success(self):
        self.write_artifacts()
        (self.artifacts / "client-vm-shard-1").rename(self.artifacts / "client-vm-shard-4")
        with self.assertRaisesRegex(ValueError, "artifact names"):
            self.join()

    def test_changed_digest_and_wrong_run_fail(self):
        self.write_artifacts()
        at = self.artifacts / "client-vm-shard-0"
        (at / "machine.jsonl").write_bytes(b"")
        with self.assertRaisesRegex(ValueError, "digest"):
            self.join()
        self.seal(at, 1)
        with self.assertRaisesRegex(ValueError, "identity"):
            self.join()
        self.seal(at, 0)
        receipt = json.loads((at / "receipt.json").read_text())
        receipt["run_id"] = "8"
        (at / "receipt.json").write_text(json.dumps(receipt))
        with self.assertRaisesRegex(ValueError, "identity"):
            self.join()

    def test_truncated_or_failing_machine_is_refused_even_if_resealed(self):
        self.write_artifacts()
        at = self.artifacts / "client-vm-shard-0"
        files = ci.plan(self.client)[0]
        events = self.report(files)
        for wrong in (events[:-1], events[: -2] + events[-1:],
                      events[:-1] + [{"type": "done", "success": False}],
                      self.report(ci.plan(self.client)[1]),
                      events + [{"type": "print"}]):
            with self.subTest(events=wrong):
                self.write_report(at, wrong)
                self.seal(at, 0)
                with self.assertRaisesRegex(ValueError, "machine"):
                    self.join()

    def test_truncated_lcov_record_and_incorrect_line_totals_are_refused(self):
        self.write_artifacts()
        at = self.artifacts / "client-vm-shard-0"
        path = at / "lcov.info"
        lcov = path.read_text()
        for wrong in (lcov.removesuffix("end_of_record\n"), lcov.replace("LF:3", "LF:4"),
                      lcov.replace("DA:1,0", "DA:1,0\nDA:1,2"), lcov + lcov,
                      lcov.replace("lib/demo.dart", "../lib/demo.dart")):
            with self.subTest(lcov=wrong):
                path.write_text(wrong)
                self.seal(at, 0)
                with self.assertRaisesRegex(ValueError, "LCOV"):
                    self.join()

    def test_required_status_admits_only_success(self):
        for result in ("failure", "cancelled", "skipped", "", "SUCCESS"):
            for index in range(4):
                with self.subTest(result=result, lane=index):
                    lanes = ["success"] * 4
                    lanes[index] = result
                    with self.assertRaisesRegex(ValueError, "Flutter prerequisite"):
                        ci.require(*lanes)
        ci.require("success", "success", "success", "success")

    def test_nonzero_flutter_process_cannot_seal_a_successful_report(self):
        expected = ci.plan(self.client)[0]
        output, stderr = self.run_report(self.report(expected), 1)
        self.assertEqual(stderr, "Flutter failure evidence: reporter=passed\n  No matched failure events.\n")
        self.assertEqual(ci.read_machine(output / "machine.jsonl", self.client, expected),
                         [(file, "a case", False) for file in expected])
        self.assertFalse((output / "receipt.json").exists())

    def run_report(self, events, exit_code, *, append="", coverage="", remove_report=False):
        self.write_report(self.root, events)
        log = self.root / "machine.jsonl"
        with log.open("a", encoding="utf-8") as stream:
            stream.write(append)
        output = self.artifacts / f"run-{len(list(self.artifacts.iterdir()))}"
        shim = self.root / "flutter"
        shim.write_text(dedent(f"""\
            #!/bin/sh
            cat '{log}'
            if [ -n '{coverage}' ]; then
                for arg; do
                    case "$arg" in
                        --coverage-path=*) printf '%s' '{coverage}' > "${{arg#*=}}" ;;
                    esac
                done
            fi
            {f"rm '{output / 'machine.jsonl'}' || exit 99" if remove_report else ''}
            {f'exit {exit_code}' if exit_code >= 0 else f'kill -{-exit_code} $$'}
            """).lstrip())
        shim.chmod(0o755)
        stderr = io.StringIO()
        with patch.dict(os.environ, PATH=f"{self.root}{os.pathsep}{os.environ['PATH']}"), \
                redirect_stdout(io.StringIO()), redirect_stderr(stderr):
            if exit_code:
                with self.assertRaisesRegex(ValueError, f"exited {exit_code}$"):
                    ci.run_shard(self.client, 0, output, "a" * 40, "7")
            else:
                ci.run_shard(self.client, 0, output, "a" * 40, "7")
        if remove_report:
            self.assertFalse((output / "machine.jsonl").exists())
        else:
            self.assertEqual((output / "machine.jsonl").read_bytes(), log.read_bytes())
        return output, stderr.getvalue()

    def test_failed_case_preceding_more_than_16k_of_successful_events(self):
        expected = ci.plan(self.client)[0]
        events = self.report(expected)
        test = events[3]["test"]
        test.update(name="an early failing case", line=17, url=(self.client / expected[0]).as_uri())
        events[4]["result"] = "failure"
        events.insert(4, {"type": "error", "testID": test["id"], "isFailure": True,
                          "error": "an assertion failed", "stackTrace": "a stack"})
        passing = []
        for test_id in range(100, 250):
            passing.extend([
                {"type": "testStart", "test": {"id": test_id, "suiteID": 0, "name": "a later passing case"}},
                {"type": "testDone", "testID": test_id, "result": "success", "hidden": False, "skipped": False},
            ])
        self.assertGreater(sum(len(json.dumps(event).encode()) + 1 for event in passing), 16_384)
        events[-1:] = [*passing, {"type": "done", "success": False}]
        output, stderr = self.run_report(events, 1)
        row = f"  failure: client/{expected[0]}:17 (test ID {test['id']})\n"
        self.assertTrue(row in stderr, "early failed test identity missing from run_shard stderr")
        self.assertLess(len(stderr.encode()), 1024)
        self.assertNotIn("a later passing case", stderr)
        self.assertFalse((output / "receipt.json").exists())

    def test_failure_summary_admits_only_owned_identity_and_handles_late_error(self):
        path = ci.plan(self.client)[0][0]
        suite = self.client / path
        marker = "PRIVATE_PAYLOAD_MARKER https://fixture.invalid/token\n::error::\x1b[31m"
        events = [
            {"type": "start", "protocolVersion": "0.1.1"},
            {"type": "suite", "suite": {"id": 0, "path": str(suite), "platform": "vm"}},
            {"type": "testStart", "test": {"id": 1, "suiteID": 0, "name": marker,
                                           "root_url": suite.as_uri(), "root_line": 18,
                                           "url": "file:///unowned/source.dart", "line": 99}},
            {"type": "testDone", "testID": 1, "result": "success", "hidden": False, "skipped": False},
            {"type": "error", "testID": 1, "error": marker, "stackTrace": marker, "isFailure": False},
            {"type": "error", "testID": 1, "error": marker, "stackTrace": marker, "isFailure": False},
            {"type": "print", "testID": 1, "message": marker},
            {"type": "testStart", "test": {"id": 2, "suiteID": 0, "name": marker,
                                           "url": "file:///unowned/source.dart", "line": 99}},
            {"type": "testDone", "testID": 2, "result": "failure", "hidden": False, "skipped": False},
            {"type": "suite", "suite": {"id": 3, "path": f"/unowned/{path}", "platform": "vm"}},
            {"type": "testStart", "test": {"id": 4, "suiteID": 3, "name": marker}},
            {"type": "testDone", "testID": 4, "result": "error", "hidden": False, "skipped": False},
            {"type": "error", "testID": 77, "error": marker, "isFailure": True},
            {"type": "error", "testID": True, "error": marker, "isFailure": True},
            {"type": marker, "testID": 1},
            {"type": "testDone", "testID": 77, "result": marker, "hidden": False, "skipped": False},
            {"type": "done", "success": False},
        ]
        _, stderr = self.run_report(events, 3, append=marker)
        self.assertEqual(stderr.splitlines(), [
            "Flutter failure evidence: reporter=failed",
            f"  error: client/{path}:18 (test ID 1)",
            f"  failure: client/{path} (test ID 2)",
            "  Some failure events did not match a selected suite and test.",
            "  Some machine evidence was incomplete or invalid.",
        ])

    def test_incomplete_cancelled_and_startup_streams_do_not_blame_a_passing_or_unfinished_case(self):
        events = self.report(ci.plan(self.client)[0])[:-1]
        events += [
            {"type": "testStart", "test": {"id": 19, "suiteID": 0, "name": "a running case"}},
            {"type": "testDone", "testID": 19, "result": "error", "hidden": False, "skipped": False},
        ]
        for stream, code, tail, reporter, incomplete in (
            ([], 1, "unstructured startup/compile error\n", "not-started", False),
            (events, 1, '{"type":broken}\n{"type":"done","success":false}', "incomplete", True),
            (events, -15, "", "incomplete; process=signalled", False),
            (events + [{"type": "done", "success": None}], 1, "", "interrupted", False),
        ):
            with self.subTest(reporter=reporter):
                output, stderr = self.run_report(stream, code, append=tail)
                self.assertEqual(stderr.splitlines(), [
                    f"Flutter failure evidence: reporter={reporter}",
                    "  No matched failure events.",
                    *(["  Some error results had no matching error event (unconfirmed)."] if stream else []),
                    *(["  Some machine evidence was incomplete or invalid."] if incomplete else []),
                ])
                self.assertFalse((output / "receipt.json").exists())

    def test_failing_report_does_not_confirm_cancelled_peer_without_error_event(self):
        expected = ci.plan(self.client)[0]
        events = self.report(expected)
        # Fail-fast can cancel a visible peer and still emit done.success=false.
        events[3]["test"].update(line=17, url=(self.client / expected[0]).as_uri())
        events[6]["test"].update(line=29, url=(self.client / expected[1]).as_uri())
        prior, peer = events[4], events[7]
        prior["result"] = peer["result"] = "error"
        events[4:8] = [*events[5:7],
                       {"type": "error", "testID": prior["testID"], "isFailure": False,
                        "error": "a real uncaught error", "stackTrace": "a stack"}, prior, peer]
        events[-1]["success"] = False
        output, stderr = self.run_report(events, 1)
        self.assertEqual(stderr.splitlines(), [
            "Flutter failure evidence: reporter=failed",
            f"  error: client/{expected[0]}:17 (test ID {prior['testID']})",
            "  Some error results had no matching error event (unconfirmed).",
        ])
        self.assertFalse((output / "receipt.json").exists())

    def test_unavailable_reporter_keeps_child_exit_without_path_or_payload(self):
        output, stderr = self.run_report(self.report(ci.plan(self.client)[0]), 23, remove_report=True)
        self.assertEqual(stderr, "Flutter failure evidence: reporter=unavailable\n")
        self.assertFalse((output / "receipt.json").exists())

    def test_suite_load_and_confirmed_rows_survive_oversized_error_payload(self):
        path = ci.plan(self.client)[0][0]
        events = [
            {"type": "start", "protocolVersion": "0.1.1"},
            {"type": "suite", "suite": {"id": 0, "path": path, "platform": "vm"}},
            {"type": "testStart", "test": {"id": 1, "suiteID": 0, "name": f"loading {path}", "groupIDs": []}},
            {"type": "error", "testID": 1, "isFailure": False, "error": "a genuine load error", "stackTrace": ""},
            {"type": "testDone", "testID": 1, "result": "error", "hidden": False, "skipped": False},
        ]
        # A discarded oversized error event cannot confirm the later terminal.
        events += [
            {"type": "testStart", "test": {"id": 22, "suiteID": 0, "name": "an unconfirmed case"}},
            {"type": "error", "testID": 22, "isFailure": False, "error": "x" * (128 * 1024)},
            {"type": "testDone", "testID": 22, "result": "error", "hidden": False, "skipped": False},
        ]
        for test_id in range(2, 22):
            events.extend([
                {"type": "testStart", "test": {"id": test_id, "suiteID": 0, "name": "arbitrary test name"}},
                {"type": "testDone", "testID": test_id, "result": "failure", "hidden": False, "skipped": False},
            ])
        events.append({"type": "done", "success": False})
        _, stderr = self.run_report(events, 1)
        self.assertEqual(stderr.splitlines(), [
            "Flutter failure evidence: reporter=failed",
            f"  suite-load error: client/{path} (test ID 1)",
            *(f"  failure: client/{path} (test ID {test_id})" for test_id in range(2, 13)),
            "  Additional matched failures omitted.",
            "  Some error results had no matching error event (unconfirmed).",
            "  Some machine evidence was incomplete or invalid.",
        ])

    def test_hidden_and_skipped_terminals_do_not_trigger_unconfirmed_notice(self):
        events = self.report(ci.plan(self.client)[0])
        events[4].update(result="error", hidden=True)
        events[7].update(result="error", skipped=True)
        events[-1]["success"] = False
        _, stderr = self.run_report(events, 1)
        self.assertEqual(stderr, "Flutter failure evidence: reporter=failed\n  No matched failure events.\n")

    def test_missing_flutter_reports_startup_without_raw_exception(self):
        git = shutil.which("git")
        assert git is not None
        (self.root / "git").symlink_to(git)
        output = self.artifacts / "run"
        with patch.dict(os.environ, PATH=str(self.root)), redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(ValueError, "^Flutter VM shard 0 could not start Flutter$"):
                ci.run_shard(self.client, 0, output, "a" * 40, "7")
        self.assertFalse((output / "receipt.json").exists())

    def test_successful_process_preserves_machine_and_lcov_receipt_and_no_failure_summary(self):
        expected = ci.plan(self.client)[0]
        lcov = "SF:lib/demo.dart\nDA:1,1\nLF:1\nLH:1\nend_of_record\n"
        output, stderr = self.run_report(self.report(expected), 0, coverage=lcov)
        self.assertEqual(stderr, "")
        self.assertEqual(ci.read_machine(output / "machine.jsonl", self.client, expected),
                         [(path, "a case", False) for path in expected])
        self.assertEqual((output / "lcov.info").read_bytes(), lcov.encode())
        self.assertEqual(ci.read_lcov(output / "lcov.info"), {"lib/demo.dart": {1: 1}})
        self.assertEqual(json.loads((output / "receipt.json").read_text()), {
            "sha": "a" * 40, "run_id": "7", "shard": 0, "client_root": str(self.client),
            "sha256": {name: hashlib.sha256((output / name).read_bytes()).hexdigest()
                       for name in ("machine.jsonl", "lcov.info")},
        })


class FlutterJoinWorkflowTest(unittest.TestCase):
    def test_join_requires_web_success_from_the_event_owned_producer(self):
        root = Path(__file__).resolve().parents[1]
        workflow = (root / ".github/workflows/ci.yml").read_text()
        join = workflow.split("\n  client:\n", 1)[1]
        gate = join.split("      - name: Require all Flutter lanes\n", 1)[1].split("      - name:", 1)[0]
        command = gate.split("        run: ", 1)[1]
        if command.startswith("|\n"):
            command = dedent(command[2:])
        results = ("success", "failure", "skipped", "cancelled", "", "SUCCESS")
        for event, standalone, folded in [("pull_request", "skipped", result) for result in results] + [
            ("pull_request", result, "success") for result in results if result != "skipped"
        ] + [("push", result, "success") for result in results] + [("push", "success", "")]:
            expected = (standalone, folded) == ("skipped", "success") if event == "pull_request" else standalone == "success"
            with self.subTest(event=event, standalone=standalone, folded=folded):
                proc = subprocess.run(["bash", "-e", "-o", "pipefail", "-c", command], cwd=root,
                                      env=dict(os.environ, CI_EVENT=event, VM_RESULT="success", CONTRACTS_RESULT="success", PLAYED_OFF_RESULT="success",
                                               WEB_RESULT=standalone, FOLDED_WEB_OUTCOME=folded), capture_output=True, text=True)
                self.assertEqual(proc.returncode, 0 if expected else 1, proc.stderr)


if __name__ == "__main__":
    unittest.main()
