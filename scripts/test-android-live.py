#!/usr/bin/env python3
"""Checks the parts of scripts/android-live that protect other people's devices, routes and data."""
import json
import os
from pathlib import Path
import runpy
import sys
import tempfile
import time
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
HOME = tempfile.TemporaryDirectory(prefix="android-live-")
os.environ["SOUNDQ_LIVE_HOME"] = HOME.name
M = runpy.run_path(str(ROOT / "scripts/android-live"), run_name="android_live_test")
LiveError = M["LiveError"]


def serve(**routes):
    return {"TCP": {p[1:]: {"HTTPS": True} for p in routes},
            "Web": {f"host.ts.net:{p[1:]}": {"Handlers": {"/": {"Proxy": t}}} for p, t in routes.items()}}


class RouteTest(unittest.TestCase):
    def test_another_apps_port_is_skipped(self):
        config = serve(p18700="http://127.0.0.1:1")
        self.assertEqual(18701, M["choose_route"](config, "http://127.0.0.1:2"))

    def test_its_own_route_is_reused(self):
        config = serve(p18700="http://127.0.0.1:1", p18702="http://127.0.0.1:2")
        self.assertEqual(18702, M["choose_route"](config, "http://127.0.0.1:2"))

    def test_a_raw_tcp_port_counts_as_used(self):
        self.assertEqual("other", M["route_target"]({"TCP": {"18700": {"TCPForward": "x"}}}, 18700))

    def test_a_reused_port_is_not_removed(self):
        calls = []
        names = M["remove_route"].__globals__
        saved = names["serve_config"], names["run"], names["tailscale"]
        self.addCleanup(lambda: names.update(serve_config=saved[0], run=saved[1], tailscale=saved[2]))
        names.update(serve_config=lambda: serve(p18700="http://127.0.0.1:9"), tailscale=lambda: "tailscale",
                     run=lambda argv, **_: calls.append(argv))
        M["remove_route"](18700, 1)
        self.assertEqual([], calls)
        M["remove_route"](18700, 9)
        self.assertEqual(1, len(calls))


class DeviceTest(unittest.TestCase):
    def test_a_phone_is_refused(self):
        live = M["Live"](ROOT)
        live.state["serial"] = "57061FDCH0042K"
        with self.assertRaisesRegex(LiveError, "Refusing"):
            M["adb"](live, "shell", "true")

    def test_driving_needs_its_own_emulator(self):
        with self.assertRaisesRegex(LiveError, "app first"):
            M["drive"](M["Live"](ROOT), ["wait:0"], None)


class BackendTest(unittest.TestCase):
    def test_the_stack_is_private_and_gets_no_ambient_credentials(self):
        os.environ["SOURCE_QUALITY_LLM_API_KEY"] = "real"
        self.addCleanup(os.environ.pop, "SOURCE_QUALITY_LLM_API_KEY")
        state = {k: 1 for k in ("api_port", "db_port", "media_port", "console_port", "redis_port")}
        env = M["compose_env"](state | {"media_url": "https://x", "jwt": "j"})
        self.assertNotIn("SOURCE_QUALITY_LLM_API_KEY", env)
        for key in ("SERVER_PORT", "POSTGRES_PORT", "MINIO_PORT", "MINIO_CONSOLE_PORT", "REDIS_PORT"):
            self.assertTrue(env[key].startswith("127.0.0.1:"), key)

    def test_each_checkout_has_its_own_project(self):
        self.assertRegex(M["Live"](ROOT).project, r"^soundq-live-[0-9a-f]{8}$")


class SweepTest(unittest.TestCase):
    def stack(self, name, source, age):
        folder = Path(HOME.name).resolve() / name
        folder.mkdir()
        file = folder / "state.json"
        file.write_text(json.dumps({"source": str(source)}))
        os.utime(file, (time.time() - age,) * 2)

    def test_only_missing_or_idle_stacks_are_removed(self):
        names = M["sweep"].__globals__
        saved, removed = names["down"], []
        self.addCleanup(names.update, down=saved)
        names["down"] = lambda live: removed.append(str(live.source))
        self.stack("busy", "/", 60)
        self.stack("idle", "/usr", 13 * 3600)
        self.stack("gone", "/no/such/checkout", 60)
        current = M["Live"](ROOT)
        self.stack(current.id, ROOT, 99 * 3600)
        M["sweep"](current)
        self.assertEqual({"/usr", "/no/such/checkout"}, set(removed))

    def test_only_its_own_docker_project_can_be_removed(self):
        with self.assertRaisesRegex(LiveError, "Refusing"):
            M["remove_project"]("omp-local-run-vruka8")


class StepTest(unittest.TestCase):
    def test_bad_steps_fail_before_anything_runs(self):
        for step in ("press:Play", "tap:", "swipe:left", "type:夏色"):
            with self.assertRaises(LiveError, msg=step):
                M["parse_step"](step)
        self.assertEqual(("type", "a:b"), M["parse_step"]("type:a:b"))

    def test_labels_prefer_an_exact_clickable_match(self):
        tree = ET.fromstring("""<hierarchy>
          <node text="Sign in" clickable="false" bounds="[0,0][10,10]"/>
          <node text="Sign in" clickable="true" bounds="[0,20][10,40]"/>
          <node text="Sign in with a code" clickable="true" bounds="[0,60][10,80]"/>
          <node content-desc="Hidden" clickable="true" bounds="[5,5][5,5]"/></hierarchy>""")
        self.assertEqual((5, 30), M["find"](tree, "Sign in"))
        self.assertEqual((5, 70), M["find"](tree, "with a code"))
        self.assertIsNone(M["find"](tree, "Hidden"))


class TypedTextTest(unittest.TestCase):
    def test_the_focused_field_is_read_back(self):
        tree = ET.fromstring("""<hierarchy><node class="android.widget.EditText" text="other" focused="false"/>
          <node class="android.widget.EditText" text="nats" focused="true"/></hierarchy>""")
        self.assertEqual("nats", M["focused_text"](tree))
        self.assertIsNone(M["focused_text"](ET.fromstring("<hierarchy/>")))


if __name__ == "__main__":
    unittest.main()
