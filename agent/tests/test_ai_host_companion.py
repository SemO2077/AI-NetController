"""Unit tests for Host-Side AI Companion (app discovery, browser disambiguation, memory & OP_AI_CONTROL)."""

import json
import os
import sys
import tempfile
import unittest
from unittest import mock

_AGENT_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
if _AGENT_DIR not in sys.path:
    sys.path.insert(0, _AGENT_DIR)

try:
    import ai_host_companion as ahc
    import agent as agent_mod
    if not hasattr(agent_mod, "OP_AI_CONTROL"):
        from agent import agent as agent_mod  # type: ignore
except ImportError:
    from agent import ai_host_companion as ahc  # type: ignore
    from agent import agent as agent_mod  # type: ignore


class TestAiHostCompanion(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self._orig_env = os.environ.get("AI_CONFIG_DIR")
        os.environ["AI_CONFIG_DIR"] = self._tmp.name
        ahc._APP_CACHE = (0.0, [])

    def tearDown(self):
        if self._orig_env is None:
            os.environ.pop("AI_CONFIG_DIR", None)
        else:
            os.environ["AI_CONFIG_DIR"] = self._orig_env
        self._tmp.cleanup()
        ahc._APP_CACHE = (0.0, [])

    def test_memory_persistence_and_structured_ops(self):
        mem0 = ahc.load_host_memory()
        self.assertEqual(mem0["defaults"], {})
        self.assertEqual(mem0["facts"], [])

        updated = ahc.update_host_memory({
            "op": "set_default",
            "category": "browser",
            "app": {"id": "zen", "name": "Zen Browser", "executable": r"C:\Zen\zen.exe"},
        })
        self.assertEqual(updated["defaults"]["browser"]["id"], "zen")

        updated = ahc.update_host_memory({"op": "add_fact", "fact": "Projects live in D:\\Code"})
        updated = ahc.update_host_memory({"op": "add_fact", "fact": "projects live in d:\\code"})  # dedup
        self.assertEqual(len(updated["facts"]), 1)

        reloaded = ahc.load_host_memory()
        self.assertEqual(reloaded["defaults"]["browser"]["name"], "Zen Browser")
        self.assertEqual(reloaded["facts"], ["Projects live in D:\\Code"])

        updated = ahc.update_host_memory({"op": "remove_fact", "fact": "d:\\code"})
        self.assertEqual(updated["facts"], [])

        updated = ahc.update_host_memory({"op": "clear_default", "category": "browser"})
        self.assertNotIn("browser", updated["defaults"])

    def test_browser_disambiguation_and_remember_default(self):
        fake_apps = [
            {"id": "zen", "name": "Zen Browser", "category": "browser", "executable": "/usr/bin/zen", "args": [], "source": "test"},
            {"id": "chrome", "name": "Google Chrome", "category": "browser", "executable": "/usr/bin/chrome", "args": [], "source": "test"},
            {"id": "firefox", "name": "Mozilla Firefox", "category": "browser", "executable": "/usr/bin/firefox", "args": [], "source": "test"},
        ]
        with mock.patch.object(ahc, "discover_installed_apps", return_value=fake_apps), \
             mock.patch.object(ahc, "_spawn_detached", return_value=(True, 12345, "")) as spawn_mock:
            # 1. No default yet -> returns needs_choice with all 3 browsers, does NOT spawn any
            res1 = ahc.launch_verified_app(category="browser", url="https://example.com")
            self.assertFalse(res1["ok"])
            self.assertTrue(res1["needs_choice"])
            self.assertEqual([c["id"] for c in res1["choices"]], ["zen", "chrome", "firefox"])
            spawn_mock.assert_not_called()

            # 2. User chooses Zen + remember=True -> launches ONLY Zen & saves default
            res2 = ahc.launch_verified_app(category="browser", app_id="zen", url="https://example.com", remember=True)
            self.assertTrue(res2["ok"])
            self.assertTrue(res2["memory_saved"])
            self.assertEqual(res2["app"]["id"], "zen")
            spawn_mock.assert_called_once_with(["/usr/bin/zen", "https://example.com"])

            # 3. Subsequent generic "open browser" -> immediately launches ONLY Zen using remembered default!
            spawn_mock.reset_mock()
            res3 = ahc.launch_verified_app(category="browser")
            self.assertTrue(res3["ok"])
            self.assertTrue(res3["used_default"])
            self.assertEqual(res3["app"]["id"], "zen")
            spawn_mock.assert_called_once_with(["/usr/bin/zen"])

    def test_url_scheme_validation_blocks_unsafe_schemes(self):
        res = ahc.launch_verified_app(category="browser", url="javascript:alert(1)")
        self.assertFalse(res["ok"])
        self.assertIn("http://", res["error"])

        res2 = ahc.launch_verified_app(category="browser", url="file:///etc/passwd")
        self.assertFalse(res2["ok"])

    def test_op_ai_control_opcode_registered(self):
        self.assertEqual(agent_mod.OP_AI_CONTROL, 0x0F)

    def test_health_snapshot_structure(self):
        snap = ahc.collect_host_health_snapshot()
        self.assertIn("hostname", snap)
        self.assertIn("anomalies", snap)
        self.assertIsInstance(snap["anomalies"], list)


if __name__ == "__main__":
    unittest.main()
